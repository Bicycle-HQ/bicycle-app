import Foundation
import Synchronization
@testable import TelemetryKit

/// A throwaway directory, removed by the caller with `remove()`.
struct TempDir {
    let url: URL
    init() {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("telemetry-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    func remove() { try? FileManager.default.removeItem(at: url) }
}

/// A clock a test moves by hand.
final class TestClock: Sendable {
    private let current: Mutex<Date>
    init(_ start: Date) { current = Mutex(start) }
    var now: Date { current.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { current.withLock { $0 = $0.addingTimeInterval(seconds) } }
    var closure: @Sendable () -> Date { { [self] in self.now } }
}

/// Records every request the exporter sends and answers with `respond`.
final class SendRecorder: Sendable {
    private let requests = Mutex<[URLRequest]>([])
    private let respond: @Sendable (URLRequest) async throws -> Int

    init(_ respond: @escaping @Sendable (URLRequest) async throws -> Int = { _ in 200 }) {
        self.respond = respond
    }

    var sent: [URLRequest] { requests.withLock { $0 } }

    var send: TelemetryExporter.Send {
        { [self] request in
            self.requests.withLock { $0.append(request) }
            let status = try await self.respond(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (Data(), response)
        }
    }

    /// Polls until `count` requests were sent or two seconds pass.
    func wait(for count: Int) async {
        for _ in 0..<200 where sent.count < count {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// Parses a payload into a Foundation object for structural comparison.
func json(_ data: Data?) -> NSObject? {
    guard let data else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? NSObject
}

func json(_ text: String) -> NSObject? { json(Data(text.utf8)) }

/// The `logRecords` of an OTLP logs body.
func logRecords(_ body: Data?) -> [[String: Any]] {
    guard let root = json(body) as? [String: Any],
          let resourceLogs = root["resourceLogs"] as? [[String: Any]],
          let scopeLogs = resourceLogs.first?["scopeLogs"] as? [[String: Any]],
          let records = scopeLogs.first?["logRecords"] as? [[String: Any]] else { return [] }
    return records
}

/// The value of attribute `key` in an OTLP attribute list, unwrapped.
func attribute(_ key: String, in object: [String: Any]) -> Any? {
    let list = object["attributes"] as? [[String: Any]] ?? []
    guard let value = list.first(where: { $0["key"] as? String == key })?["value"] as? [String: Any] else { return nil }
    return value.values.first
}

/// The metrics of an OTLP metrics body, by name.
func metricsByName(_ body: Data?) -> [String: [String: Any]] {
    guard let root = json(body) as? [String: Any],
          let resourceMetrics = root["resourceMetrics"] as? [[String: Any]],
          let scopeMetrics = resourceMetrics.first?["scopeMetrics"] as? [[String: Any]],
          let metrics = scopeMetrics.first?["metrics"] as? [[String: Any]] else { return [:] }
    return Dictionary(metrics.map { ($0["name"] as? String ?? "", $0) }, uniquingKeysWith: { a, _ in a })
}
