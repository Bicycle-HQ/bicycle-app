import Foundation
import Testing
@testable import TelemetryKit

/// OTLP/HTTP JSON for the three signals, compared structurally against hand-written fixtures.
struct OTLPEncoderTests {

    static let t = Date(timeIntervalSince1970: 1_700_000_000)
    static let turnId = UUID(uuidString: "00000000-0000-0000-0000-0000000000AB")!
    static let resource = [TelemetryAttribute("service.name", .string("saral-mac"))]

    static let sample = TurnSample(
        turnId: turnId, silenceMs: 400, stopToFinalMs: 120, finalToTokenMs: 300,
        tokenToAudioMs: nil, stopToAudioMs: nil, bargeInStopMs: nil,
        end: .replyEnd, boardId: nil, repoHash: nil)

    static let resourceJSON = #"{"attributes":[{"key":"service.name","value":{"stringValue":"saral-mac"}}]}"#
    static let scopeJSON = #"{"name":"saral.telemetry","version":"1"}"#
    static let turnAttributesJSON = #"""
    [{"key":"turn.end","value":{"stringValue":"reply_end"}},
     {"key":"turn.silence_ms","value":{"intValue":"400"}},
     {"key":"turn.stop_to_final_ms","value":{"intValue":"120"}},
     {"key":"turn.final_to_token_ms","value":{"intValue":"300"}}]
    """#

    @Test func tracesGolden() {
        let data = OTLPEncoder.traces([TelemetryRecord(.turn(Self.sample), at: Self.t)], resource: Self.resource)
        let expected = """
        {"resourceSpans":[{"resource":\(Self.resourceJSON),"scopeSpans":[{"scope":\(Self.scopeJSON),"spans":[
          {"traceId":"000000000000000000000000000000ab","spanId":"37b1820fa5107ed6","name":"voice.turn","kind":2,
           "startTimeUnixNano":"1699999999180000000","endTimeUnixNano":"1700000000000000000",
           "attributes":\(Self.turnAttributesJSON)},
          {"traceId":"000000000000000000000000000000ab","spanId":"2163c0d4e10a6157","parentSpanId":"37b1820fa5107ed6",
           "name":"voice.turn.silence","kind":1,
           "startTimeUnixNano":"1699999999180000000","endTimeUnixNano":"1699999999580000000"},
          {"traceId":"000000000000000000000000000000ab","spanId":"a58728d221b0cdc9","parentSpanId":"37b1820fa5107ed6",
           "name":"voice.turn.stop_to_final","kind":1,
           "startTimeUnixNano":"1699999999580000000","endTimeUnixNano":"1699999999700000000"},
          {"traceId":"000000000000000000000000000000ab","spanId":"515a5e371cc20224","parentSpanId":"37b1820fa5107ed6",
           "name":"voice.turn.final_to_token","kind":1,
           "startTimeUnixNano":"1699999999700000000","endTimeUnixNano":"1700000000000000000"}
        ]}]}]}
        """
        #expect(json(expected) != nil)
        #expect(json(data) == json(expected))
    }

    @Test func metricsGolden() {
        let records = [
            TelemetryRecord(.turn(Self.sample), at: Self.t),
            TelemetryRecord(.error(kind: .asr, code: ErrorCode("asr.timeout")), at: Self.t),
        ]
        let data = OTLPEncoder.metrics(records, resource: Self.resource,
                                       start: Self.t.addingTimeInterval(-10), end: Self.t)
        let window = #""startTimeUnixNano":"1699999990000000000","timeUnixNano":"1700000000000000000""#
        let bounds = "[50,100,200,300,500,750,1000,1500,2000,3000,5000]"
        let expected = """
        {"resourceMetrics":[{"resource":\(Self.resourceJSON),"scopeMetrics":[{"scope":\(Self.scopeJSON),"metrics":[
          {"name":"turn.stop_to_final","unit":"ms","histogram":{"aggregationTemporality":2,"dataPoints":[
            {\(window),"count":"1","sum":120,
             "bucketCounts":["0","0","1","0","0","0","0","0","0","0","0","0"],
             "explicitBounds":\(bounds),"min":120,"max":120}]}},
          {"name":"turn.final_to_token","unit":"ms","histogram":{"aggregationTemporality":2,"dataPoints":[
            {\(window),"count":"1","sum":300,
             "bucketCounts":["0","0","0","1","0","0","0","0","0","0","0","0"],
             "explicitBounds":\(bounds),"min":300,"max":300}]}},
          {"name":"turn.count","unit":"1","sum":{"aggregationTemporality":2,"isMonotonic":true,"dataPoints":[
            {\(window),"asInt":"1","attributes":[{"key":"end","value":{"stringValue":"reply_end"}}]}]}},
          {"name":"error.count","unit":"1","sum":{"aggregationTemporality":2,"isMonotonic":true,"dataPoints":[
            {\(window),"asInt":"1","attributes":[{"key":"kind","value":{"stringValue":"asr"}}]}]}}
        ]}]}]}
        """
        #expect(json(expected) != nil)
        #expect(json(data) == json(expected))
    }

    @Test func logsGolden() {
        let records = [
            TelemetryRecord(.turn(Self.sample), at: Self.t),
            TelemetryRecord(.conversationStarted, at: Self.t),
            TelemetryRecord(.error(kind: .asr, code: ErrorCode("asr.timeout")), at: Self.t),
        ]
        let data = OTLPEncoder.logs(records, resource: Self.resource)
        let time = #""timeUnixNano":"1700000000000000000","observedTimeUnixNano":"1700000000000000000""#
        let expected = """
        {"resourceLogs":[{"resource":\(Self.resourceJSON),"scopeLogs":[{"scope":\(Self.scopeJSON),"logRecords":[
          {\(time),"severityNumber":9,"severityText":"INFO","body":{"stringValue":"voice.turn"},
           "attributes":\(Self.turnAttributesJSON),
           "traceId":"000000000000000000000000000000ab","spanId":"37b1820fa5107ed6"},
          {\(time),"severityNumber":9,"severityText":"INFO","body":{"stringValue":"conversation.started"}},
          {\(time),"severityNumber":17,"severityText":"ERROR","body":{"stringValue":"error"},
           "attributes":[{"key":"error.kind","value":{"stringValue":"asr"}},
                         {"key":"error.code","value":{"stringValue":"asr.timeout"}}]}
        ]}]}]}
        """
        #expect(json(expected) != nil)
        #expect(json(data) == json(expected))
    }

    @Test func histogramBucketsFollowExplicitBoundsUpperInclusive() {
        let values = [50, 51, 100, 5000, 5001, 7000]
        let records = values.map {
            TelemetryRecord(.turn(TurnSample(turnId: nil, stopToFinalMs: $0, end: .audio)), at: Self.t)
        }
        let data = OTLPEncoder.metrics(records, resource: [], start: Self.t, end: Self.t)
        let root = json(data) as? [String: Any]
        let metrics = ((root?["resourceMetrics"] as? [[String: Any]])?.first?["scopeMetrics"] as? [[String: Any]])?
            .first?["metrics"] as? [[String: Any]] ?? []
        let histogram = metrics.first { $0["name"] as? String == "turn.stop_to_final" }?["histogram"] as? [String: Any]
        let point = (histogram?["dataPoints"] as? [[String: Any]])?.first
        #expect(point?["bucketCounts"] as? [String] == ["1", "2", "0", "0", "0", "0", "0", "0", "0", "0", "1", "2"])
        #expect(point?["count"] as? String == "6")
        let count = metrics.first { $0["name"] as? String == "turn.count" }?["sum"] as? [String: Any]
        let countPoint = (count?["dataPoints"] as? [[String: Any]])?.first
        #expect(countPoint?["asInt"] as? String == "6")
    }

    @Test func emptySignalsAreNil() {
        let records = [TelemetryRecord(.conversationStarted, at: Self.t)]
        #expect(OTLPEncoder.traces(records, resource: []) == nil)
        #expect(OTLPEncoder.metrics(records, resource: [], start: Self.t, end: Self.t) == nil)
        #expect(OTLPEncoder.logs(records, resource: []) != nil)
        #expect(OTLPEncoder.logs([], resource: []) == nil)
    }

    @Test func otherEventsCarryTheirClosedAttributes() {
        let records = [
            TelemetryRecord(.conversationEnded(turns: 7), at: Self.t),
            TelemetryRecord(.modelLoaded(model: .smartTurn, ms: 812), at: Self.t),
            TelemetryRecord(.fallback(model: .voiceLLM, from: .onDevice, to: .cloud), at: Self.t),
        ]
        let logs = logRecords(OTLPEncoder.logs(records, resource: []))
        #expect(logs.count == 3)
        #expect((logs[0]["body"] as? [String: String])?["stringValue"] == "conversation.ended")
        #expect(attribute("conversation.turns", in: logs[0]) as? String == "7")
        #expect((logs[1]["body"] as? [String: String])?["stringValue"] == "model.loaded")
        #expect(attribute("model", in: logs[1]) as? String == "smart_turn")
        #expect(attribute("model.load_ms", in: logs[1]) as? String == "812")
        #expect((logs[2]["body"] as? [String: String])?["stringValue"] == "fallback")
        #expect(attribute("fallback.from", in: logs[2]) as? String == "on_device")
        #expect(attribute("fallback.to", in: logs[2]) as? String == "cloud")
        #expect(logs[2]["severityText"] as? String == "WARN")
    }

    /// No signal may carry the board name or path, only the id and the salted hash.
    @Test func privacyNoBoardNameOrPathInAnyPayload() {
        let identity = TelemetryIdentity(platformUUID: { "device" }, fallback: .init(load: { nil }, save: { _ in }))
        let boardName = "Secret Plan"
        let repoPath = "/Users/x/acme-private"
        let sample = TurnSample(
            turnId: UUID(), silenceMs: 300, stopToFinalMs: 100, finalToTokenMs: 200,
            tokenToAudioMs: 150, stopToAudioMs: 450, bargeInStopMs: 80,
            end: .interrupted, boardId: UUID(), repoHash: identity.hashRepo(repoPath))
        let records = [
            TelemetryRecord(.turn(sample), at: Self.t),
            TelemetryRecord(.error(kind: .storage, code: ErrorCode(repoPath)), at: Self.t),
            TelemetryRecord(.error(kind: .other, code: ErrorCode(boardName)), at: Self.t),
        ]
        let resource = identity.resourceAttributes(serviceVersion: "1", build: "1", osVersion: "15", debug: false)
        let payloads = [
            OTLPEncoder.traces(records, resource: resource),
            OTLPEncoder.metrics(records, resource: resource, start: Self.t, end: Self.t),
            OTLPEncoder.logs(records, resource: resource),
        ]
        for payload in payloads {
            let text = String(decoding: try! #require(payload), as: UTF8.self)
            #expect(!text.contains("Secret Plan"))
            #expect(!text.contains("Secret"))
            #expect(!text.contains("acme-private"))
            #expect(!text.contains("/Users/x"))
            #expect(!text.contains("acme"))
        }
        let traces = String(decoding: payloads[0]!, as: UTF8.self)
        #expect(traces.contains(identity.hashRepo(repoPath)))
    }
}
