import Foundation
import Synchronization
import Testing
@testable import TelemetryKit

/// Buffering, batching, retry and drop rules of the OTLP exporter.
/// `conversationStarted` / `conversationEnded` produce only a logs payload, so one flush is one request.
struct TelemetryExporterTests {

    static let base = URL(string: "https://telemetry.example.test")!

    static func exporter(
        _ recorder: SendRecorder,
        authorize: @escaping TelemetryExporter.Authorize = { _ in },
        isEnabled: @escaping @Sendable () -> Bool = { true },
        batchSize: Int = 200,
        bufferCap: Int = 2000
    ) -> TelemetryExporter {
        TelemetryExporter(
            baseURL: base, resource: [TelemetryAttribute("service.name", .string("saral-mac"))],
            send: recorder.send, authorize: authorize, isEnabled: isEnabled,
            batchSize: batchSize, bufferCap: bufferCap)
    }

    @Test func flushPostsJSONToTheOTLPPaths() async {
        let recorder = SendRecorder()
        let exporter = Self.exporter(recorder)
        exporter.record(.turn(TurnSample(turnId: UUID(), stopToFinalMs: 100, end: .audio)))
        await exporter.flush()
        let paths = Set(recorder.sent.compactMap { $0.url?.path })
        #expect(paths == ["/v1/otlp/v1/traces", "/v1/otlp/v1/metrics", "/v1/otlp/v1/logs"])
        for request in recorder.sent {
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
            #expect(json(request.httpBody) != nil)
        }
        #expect(exporter.bufferedCount == 0)
    }

    @Test func batchingThresholdFlushesOnItsOwn() async {
        let recorder = SendRecorder()
        let exporter = Self.exporter(recorder, batchSize: 5)
        for _ in 0..<4 { exporter.record(.conversationStarted) }
        try? await Task.sleep(for: .milliseconds(100))
        #expect(recorder.sent.isEmpty)
        exporter.record(.conversationStarted)
        await recorder.wait(for: 1)
        #expect(recorder.sent.count == 1)
        #expect(logRecords(recorder.sent.first?.httpBody).count == 5)
    }

    @Test func unauthorizedRetriesOnceAnonymously() async {
        let recorder = SendRecorder { request in
            request.value(forHTTPHeaderField: "Authorization") == nil ? 200 : 401
        }
        let exporter = Self.exporter(recorder, authorize: { request in
            request.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        })
        exporter.record(.conversationStarted)
        await exporter.flush()
        #expect(recorder.sent.count == 2)
        #expect(recorder.sent.first?.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
        #expect(recorder.sent.last?.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(recorder.sent.first?.httpBody == recorder.sent.last?.httpBody)
        await exporter.flush()
        #expect(recorder.sent.count == 2)
    }

    @Test func serverErrorKeepsTheBatchForOneRetryThenDrops() async {
        let recorder = SendRecorder { _ in 503 }
        let exporter = Self.exporter(recorder)
        exporter.record(.conversationEnded(turns: 1))
        await exporter.flush()
        #expect(recorder.sent.count == 1)
        exporter.record(.conversationEnded(turns: 2))
        await exporter.flush()
        #expect(recorder.sent.count == 2)
        #expect(logRecords(recorder.sent[1].httpBody).count == 2)
        await exporter.flush()
        #expect(recorder.sent.count == 3)
        let third = logRecords(recorder.sent[2].httpBody)
        #expect(third.count == 1)
        #expect(third.first.flatMap { attribute("conversation.turns", in: $0) } as? String == "2")
        await exporter.flush()
        #expect(recorder.sent.count == 3)
    }

    @Test func networkErrorIsRetriedLikeAServerError() async {
        let fail = Mutex(true)
        let recorder = SendRecorder { _ in
            if fail.withLock({ $0 }) { throw URLError(.notConnectedToInternet) }
            return 200
        }
        let exporter = Self.exporter(recorder)
        exporter.record(.conversationStarted)
        await exporter.flush()
        fail.withLock { $0 = false }
        await exporter.flush()
        #expect(recorder.sent.count == 2)
        #expect(logRecords(recorder.sent[1].httpBody).count == 1)
    }

    @Test func clientErrorDropsAtOnce() async {
        let recorder = SendRecorder { _ in 400 }
        let exporter = Self.exporter(recorder)
        exporter.record(.conversationStarted)
        await exporter.flush()
        await exporter.flush()
        #expect(recorder.sent.count == 1)
    }

    @Test func bufferIsCappedDroppingTheOldest() async {
        let recorder = SendRecorder()
        let exporter = Self.exporter(recorder, bufferCap: 3)
        for turns in 0..<5 { exporter.record(.conversationEnded(turns: turns)) }
        #expect(exporter.bufferedCount == 3)
        await exporter.flush()
        let turns = logRecords(recorder.sent.first?.httpBody).compactMap { attribute("conversation.turns", in: $0) as? String }
        #expect(turns == ["2", "3", "4"])
    }

    @Test func disabledSendsNothing() async {
        let recorder = SendRecorder()
        let exporter = Self.exporter(recorder, isEnabled: { false })
        exporter.record(.conversationStarted)
        #expect(exporter.bufferedCount == 0)
        await exporter.flush()
        #expect(recorder.sent.isEmpty)
    }

    @Test func flushWithTimeoutReturnsEvenWhenTheServerHangs() async {
        let hanging = SendRecorder { _ in
            try await Task.sleep(for: .seconds(5))
            return 200
        }
        let slow = Self.exporter(hanging)
        slow.record(.conversationStarted)
        let clock = ContinuousClock()
        let started = clock.now
        let finished = await slow.flush(timeout: .milliseconds(100))
        #expect(!finished)
        #expect(clock.now - started < .seconds(2))

        let recorder = SendRecorder()
        let fast = Self.exporter(recorder)
        fast.record(.conversationStarted)
        #expect(await fast.flush(timeout: .seconds(2)))
        #expect(recorder.sent.count == 1)
    }

    @Test func periodicFlushRunsOnTheInterval() async {
        let recorder = SendRecorder()
        let exporter = TelemetryExporter(
            baseURL: Self.base, resource: [], send: recorder.send,
            flushInterval: .milliseconds(50))
        await exporter.start()
        exporter.record(.conversationStarted)
        await recorder.wait(for: 1)
        await exporter.stop()
        #expect(recorder.sent.count == 1)
    }

    @Test func metricsAreCumulativeSinceTheExporterStarted() async {
        let launch = Date(timeIntervalSince1970: 1_700_000_000)
        let failNextMetrics = Mutex(false)
        let recorder = SendRecorder { request in
            guard request.url?.path.hasSuffix("/metrics") == true else { return 200 }
            return failNextMetrics.withLock { fail in defer { fail = false }; return fail ? 503 : 200 }
        }
        let exporter = TelemetryExporter(
            baseURL: Self.base, resource: [], send: recorder.send, now: { launch })
        exporter.record(.turn(TurnSample(turnId: nil, stopToFinalMs: 100, end: .audio)))
        await exporter.flush()
        exporter.record(.turn(TurnSample(turnId: nil, stopToFinalMs: 300, end: .audio)))
        failNextMetrics.withLock { $0 = true }
        await exporter.flush()
        exporter.record(.conversationStarted)
        await exporter.flush()
        exporter.record(.conversationStarted)
        await exporter.flush()

        let metrics = recorder.sent.filter { $0.url?.path.hasSuffix("/metrics") == true }
        #expect(metrics.count == 4)
        let last = metricsByName(metrics.last?.httpBody)
        let histogram = last["turn.stop_to_final"]?["histogram"] as? [String: Any]
        let point = (histogram?["dataPoints"] as? [[String: Any]])?.first
        #expect(histogram?["aggregationTemporality"] as? Int == 2)
        #expect(point?["count"] as? String == "2")
        #expect(point?["sum"] as? Double == 400)
        #expect(point?["startTimeUnixNano"] as? String == "1700000000000000000")
        let count = last["turn.count"]?["sum"] as? [String: Any]
        #expect(count?["aggregationTemporality"] as? Int == 2)
        #expect((count?["dataPoints"] as? [[String: Any]])?.first?["asInt"] as? String == "2")
    }

    @Test func newSeriesStartAtZeroAndTotalsRepeatEveryMinute() async {
        let launch = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = Mutex(launch)
        let recorder = SendRecorder()
        let exporter = TelemetryExporter(
            baseURL: Self.base, resource: [], send: recorder.send, now: { clock.withLock { $0 } })
        func metrics() -> [URLRequest] { recorder.sent.filter { $0.url?.path.hasSuffix("/metrics") == true } }
        func turns(_ request: URLRequest?) -> String? {
            let count = metricsByName(request?.httpBody)["turn.count"]?["sum"] as? [String: Any]
            return (count?["dataPoints"] as? [[String: Any]])?.first?["asInt"] as? String
        }

        clock.withLock { $0 = launch.addingTimeInterval(5) }
        exporter.record(.turn(TurnSample(turnId: nil, stopToFinalMs: 100, end: .audio)))
        await exporter.flush()
        #expect(metrics().count == 2)
        #expect(turns(metrics().first) == "0")
        let zero = metricsByName(metrics().first?.httpBody)["turn.stop_to_final"]?["histogram"] as? [String: Any]
        #expect((zero?["dataPoints"] as? [[String: Any]])?.first?["count"] as? String == "0")
        #expect(turns(metrics().last) == "1")

        clock.withLock { $0 = launch.addingTimeInterval(35) }
        await exporter.flush()
        #expect(metrics().count == 2)

        clock.withLock { $0 = launch.addingTimeInterval(66) }
        await exporter.flush()
        #expect(metrics().count == 3)
        #expect(turns(metrics().last) == "1")
    }
}
