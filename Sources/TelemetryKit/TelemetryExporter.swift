import Foundation
import Synchronization

/// 401 retries once without auth; 429/5xx/no network keeps the batch for one more flush, then drops it.
public actor TelemetryExporter {

    public typealias Send = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    public typealias Authorize = @Sendable (inout URLRequest) async -> Void

    public static func urlSessionSend(_ session: URLSession = .shared) -> Send {
        { request in
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            return (data, http)
        }
    }

    enum Signal: String, CaseIterable { case traces, metrics, logs }

    private let baseURL: URL
    private let resource: [TelemetryAttribute]
    private let send: Send
    private let authorize: Authorize
    private let isEnabled: @Sendable () -> Bool
    private let now: @Sendable () -> Date
    private let batchSize: Int
    private let flushInterval: Duration
    private let inbox: Inbox

    private var retry: [Signal: [TelemetryRecord]] = [:]
    private var totals = MetricTotals()
    private let started: Date
    private var metricsPending = false
    private var lastMetricsPost: Date?
    /// Re-sent this often so a series always has the two points `rate()` needs and never goes stale (5 min).
    static let metricsHeartbeat: TimeInterval = 60
    private var running: Task<Void, Never>?
    private var timer: Task<Void, Never>?

    public init(
        baseURL: URL,
        resource: [TelemetryAttribute],
        send: @escaping Send,
        authorize: @escaping Authorize = { _ in },
        isEnabled: @escaping @Sendable () -> Bool = { true },
        now: @escaping @Sendable () -> Date = { Date() },
        batchSize: Int = 200,
        bufferCap: Int = 2000,
        flushInterval: Duration = .seconds(10)
    ) {
        self.baseURL = baseURL
        self.resource = resource
        self.send = send
        self.authorize = authorize
        self.isEnabled = isEnabled
        self.now = now
        self.batchSize = max(1, batchSize)
        self.flushInterval = flushInterval
        self.inbox = Inbox(cap: max(1, bufferCap))
        self.started = now()
    }

    /// Never blocks.
    public nonisolated func record(_ event: TelemetryEvent) {
        guard isEnabled() else { return }
        let count = inbox.append(TelemetryRecord(event, at: now()))
        if count == batchSize {
            Task { await self.flush() }
        }
    }

    public nonisolated var bufferedCount: Int { inbox.count }

    public func start() {
        guard timer == nil else { return }
        let interval = flushInterval
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                await self.flush()
            }
        }
    }

    public func stop() {
        timer?.cancel()
        timer = nil
    }

    public func flush() async {
        while let current = running { await current.value }
        let task = Task { await self.performFlush() }
        running = task
        await task.value
        if running == task { running = nil }
    }

    public nonisolated func flush(timeout: Duration) async -> Bool {
        let claimed = Mutex(false)
        let claim: @Sendable () -> Bool = {
            claimed.withLock { done in
                defer { done = true }
                return !done
            }
        }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            Task {
                await self.flush()
                if claim() { continuation.resume(returning: true) }
            }
            Task {
                try? await Task.sleep(for: timeout)
                if claim() { continuation.resume(returning: false) }
            }
        }
    }

    private func performFlush() async {
        let fresh = inbox.drain()
        guard isEnabled() else {
            retry = [:]
            return
        }
        var next = totals
        if next.add(fresh) { metricsPending = true }
        let zeros = totals.startingAtZero(next)
        totals = next
        for signal in Signal.allCases {
            if signal == .metrics {
                let time = now()
                let due = metricsPending
                    || lastMetricsPost.map { time.timeIntervalSince($0) >= Self.metricsHeartbeat } ?? false
                guard due, let body = OTLPEncoder.metrics(totals, resource: resource, start: started, end: time)
                else { continue }
                if let zeros, let zeroBody = OTLPEncoder.metrics(zeros, resource: resource, start: started,
                                                                  end: time.addingTimeInterval(-0.001)) {
                    _ = await post(signal, zeroBody)
                }
                metricsPending = await post(signal, body) == .retry
                if !metricsPending { lastMetricsPost = time }
                continue
            }
            let carried = retry.removeValue(forKey: signal) ?? []
            let new = fresh.filter { Self.belongs($0, to: signal) }
            let batch = carried + new
            let body: Data? = switch signal {
            case .traces: OTLPEncoder.traces(batch, resource: resource)
            case .logs: OTLPEncoder.logs(batch, resource: resource)
            case .metrics: nil
            }
            guard let body else { continue }
            if await post(signal, body) == .retry, !new.isEmpty {
                retry[signal] = new
            }
        }
    }

    private static func belongs(_ record: TelemetryRecord, to signal: Signal) -> Bool {
        switch (signal, record.event) {
        case (.logs, .span): false
        case (.logs, _), (.traces, .turn), (.traces, .span): true
        default: false
        }
    }

    private enum Outcome { case done, retry }

    private func post(_ signal: Signal, _ body: Data) async -> Outcome {
        var request = URLRequest(url: baseURL.appending(path: "v1/otlp/v1/\(signal.rawValue)"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        request.timeoutInterval = 10
        var authorized = request
        await authorize(&authorized)
        let status = await self.status(of: authorized)
        guard status == 401 else { return Self.classify(status) }
        request.setValue(nil, forHTTPHeaderField: "Authorization")
        return Self.classify(await self.status(of: request))
    }

    private func status(of request: URLRequest) async -> Int? {
        try? await send(request).1.statusCode
    }

    private static func classify(_ status: Int?) -> Outcome {
        guard let status else { return .retry }
        if status == 429 || (500...599).contains(status) { return .retry }
        return .done
    }
}

private final class Inbox: Sendable {
    private let records = Mutex<[TelemetryRecord]>([])
    private let cap: Int

    init(cap: Int) { self.cap = cap }

    func append(_ record: TelemetryRecord) -> Int {
        records.withLock { list in
            list.append(record)
            if list.count > cap { list.removeFirst(list.count - cap) }
            return list.count
        }
    }

    func drain() -> [TelemetryRecord] {
        records.withLock { list in
            defer { list = [] }
            return list
        }
    }

    var count: Int { records.withLock { $0.count } }
}
