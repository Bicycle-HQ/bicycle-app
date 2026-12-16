import Base
import RuntimeCore
import Foundation

/// Unlike a task group, does not wait for an operation that ignores cancellation: it is cancelled and left to finish.
public enum Deadline {
    public enum Outcome<T: Sendable>: Sendable {
        case value(T)
        case failed(any Error)
        case timedOut
    }

    public static func race<T: Sendable>(_ budget: Duration,
                                         _ operation: @escaping @Sendable () async throws -> T) async -> Outcome<T> {
        let gate = ResumeOnce<Outcome<T>>()
        let work = Task {
            do { gate.resume(.value(try await operation())) } catch { gate.resume(.failed(error)) }
        }
        let timer = Task {
            try? await sleepWithoutStalling(for: budget)
            gate.resume(.timedOut)
        }
        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { gate.install($0) }
        } onCancel: {
            gate.resume(.failed(CancellationError()))
        }
        work.cancel()
        timer.cancel()
        return outcome
    }
}

/// Including a caller that arrives before the continuation is installed.
final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?
    private var result: T?

    func install(_ continuation: CheckedContinuation<T, Never>) {
        lock.lock()
        if let result {
            lock.unlock()
            continuation.resume(returning: result)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func resume(_ value: T) {
        lock.lock()
        guard result == nil else { lock.unlock(); return }
        result = value
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: value)
    }
}

/// On timeout or error the fused order is returned unchanged.
public struct BudgetedBoardReranker: BoardReranking {
    public let inner: any BoardReranking
    public let budget: Duration
    /// Read on every rerank, so a dev-mode floor applies from the next turn.
    private let floor: @Sendable () -> Double?
    private let trace: @Sendable (String) -> Void

    public var relevanceFloor: Double? { floor() }

    public var rerankMode: BoardRerankMode? { inner.rerankMode }
    public var localModelState: LocalRerankModelState? { inner.localModelState }
    public var candidatePool: Int? { inner.candidatePool }

    public init(_ inner: any BoardReranking, budget: Duration, relevanceFloor: Double? = nil,
                trace: @escaping @Sendable (String) -> Void = { _ in }) {
        self.init(inner, budget: budget, floor: { relevanceFloor }, trace: trace)
    }

    public init(_ inner: any BoardReranking, budget: Duration, floor: @escaping @Sendable () -> Double?,
                trace: @escaping @Sendable (String) -> Void = { _ in }) {
        self.inner = inner
        self.budget = budget
        self.floor = floor
        self.trace = trace
    }

    private static func logLine(body: [String: Any], answers: [String: Any]?, failure: String?) -> String {
        JevCallLog.line(kind: "rerank", operationID: nil, state: body["state"] as? [String: Any] ?? [:],
                        questions: body["questions"] as? [String: Any] ?? [:], answers: answers,
                        failure: failure)
    }

    public func rerank(query: String, candidates: [BoardPassage]) async throws -> [BoardPassage] {
        guard !candidates.isEmpty else { return candidates }
        let inner = self.inner
        switch await Deadline.race(budget, { try await inner.rerank(query: query, candidates: candidates) }) {
        case let .value(reranked):
            guard let relevanceFloor = floor() else { return reranked }
            return reranked.filter { ($0.relevance ?? 1) >= relevanceFloor }
        case let .failed(error):
            trace("board rerank failed; keeping fused order — \(error.localizedDescription)")
            return candidates.markedUnranked()
        case .timedOut:
            trace("board rerank exceeded \(budget); keeping fused order")
            return candidates.markedUnranked()
        }
    }
}

/// Apart from the reranker so `TurnRouterQuestions` lists it on every platform, WASI included.
public enum JevRerankQuestion {
    /// `prompt.yaml` version `generic-1`, verbatim.
    public static let template =
        "Document `documents.{id}` is relevant to `query`: it contains information that answers or directly addresses it."
    public static let criteria: [String: String] = [
        "true": "The document contains information that answers the query or directly addresses what it asks about.",
        "false": "The document is only loosely related, on a similar topic, or does not address what the query asks.",
    ]

    public static func question(id: String) -> [String: Any] {
        [
            "type": "noul",
            "instructions": template.replacingOccurrences(of: "{id}", with: id),
            "criteria": criteria,
        ]
    }
}

// URLSession (FoundationNetworking) is missing on WASI.
#if !os(WASI)
/// Wire shape follows github.com/hev/reranker: one request, one Noul question per document id; each
/// `noul` is the relevance probability.
public struct JevBoardReranker: BoardReranking {
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    public enum Failure: LocalizedError, Equatable {
        case notConfigured
        case badStatus(Int)
        case malformed(String)

        public var errorDescription: String? {
            switch self {
            case .notConfigured: return "System One is not configured"
            case let .badStatus(status): return "System One returned HTTP \(status)"
            case let .malformed(detail): return "Malformed rerank response: \(detail)"
            }
        }
    }

    /// `prompt.yaml` version `generic-1`, verbatim.
    public static let questionTemplate = JevRerankQuestion.template
    public static let criteria: [String: String] = JevRerankQuestion.criteria

    private let endpoint: @Sendable () -> JevEndpoint?
    private let transport: Transport
    /// `nil` writes nothing.
    private let callLog: @Sendable () -> (@Sendable (String) -> Void)?

    /// A nil `endpoint` fails with `notConfigured`; the budgeted wrapper keeps the fused order.
    public init(endpoint: @escaping @Sendable () -> JevEndpoint?,
                transport: @escaping Transport = { try await BicycleAuthorization.data(for: $0) },
                callLog: @escaping @Sendable () -> (@Sendable (String) -> Void)? = { nil }) {
        self.endpoint = endpoint
        self.transport = transport
        self.callLog = callLog
    }

    public var rerankMode: BoardRerankMode? { .jev }

    public static func documentID(_ index: Int) -> String { String(format: "D%02d", index) }

    public static func question(id: String) -> [String: Any] { JevRerankQuestion.question(id: id) }

    public static func body(query: String, candidates: [BoardPassage]) -> [String: Any] {
        var documents: [String: Any] = [:]
        var questions: [String: Any] = [:]
        for (index, candidate) in candidates.enumerated() {
            let id = documentID(index)
            documents[id] = ["title": candidate.chunk.title, "text": candidate.text]
            questions[id] = question(id: id)
        }
        return ["state": ["query": query, "documents": documents], "questions": questions]
    }

    private static func logLine(body: [String: Any], answers: [String: Any]?, failure: String?) -> String {
        JevCallLog.line(kind: "rerank", operationID: nil, state: body["state"] as? [String: Any] ?? [:],
                        questions: body["questions"] as? [String: Any] ?? [:], answers: answers,
                        failure: failure)
    }

    public func rerank(query: String, candidates: [BoardPassage]) async throws -> [BoardPassage] {
        guard !candidates.isEmpty else { return candidates }
        guard let endpoint = endpoint() else { throw Failure.notConfigured }
        let body = Self.body(query: query, candidates: candidates)
        let request = try SystemOneRoute.request(
            endpoint: endpoint, state: body["state"] as? [String: Any] ?? [:],
            questions: body["questions"] as? [String: Any] ?? [:], timeout: 3.5)

        let log = callLog()
        let answers: [String: Any]
        do {
            let (data, response) = try await transport(request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else { throw Failure.badStatus(status) }
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let read = root["answers"] as? [String: Any]
            else { throw Failure.malformed("missing answers") }
            answers = read
        } catch {
            log?(Self.logLine(body: body, answers: nil, failure: error.localizedDescription))
            throw error
        }
        log?(Self.logLine(body: body, answers: answers, failure: nil))

        var scored: [(index: Int, passage: BoardPassage)] = []
        for (index, candidate) in candidates.enumerated() {
            let id = Self.documentID(index)
            guard let answer = answers[id] as? [String: Any],
                  let probability = (answer["noul"] as? NSNumber)?.doubleValue
            else { throw Failure.malformed("missing noul \(id)") }
            var passage = candidate
            passage.relevance = probability
            passage.rerankScore = probability
            scored.append((index, passage))
        }
        scored.sort {
            ($0.passage.relevance ?? 0) != ($1.passage.relevance ?? 0)
                ? ($0.passage.relevance ?? 0) > ($1.passage.relevance ?? 0)
                : $0.index < $1.index
        }
        return scored.map(\.passage)
    }
}
#endif

/// To rerank nothing while the model downloads, return `nil` from `active`.
public struct LocalFirstBoardReranker: BoardReranking {
    public let local: any LocalBoardReranking
    public let fallback: any BoardReranking

    public init(local: any LocalBoardReranking, fallback: any BoardReranking) {
        self.local = local
        self.fallback = fallback
    }

    private var active: (any BoardReranking)? {
        local.modelState == .ready ? local : fallback
    }

    public var rerankMode: BoardRerankMode? { active?.rerankMode ?? .off }
    public var localModelState: LocalRerankModelState? { local.modelState }
    public var candidatePool: Int? { active?.candidatePool }

    public func rerank(query: String, candidates: [BoardPassage]) async throws -> [BoardPassage] {
        guard let active else { return candidates }
        return try await active.rerank(query: query, candidates: candidates)
    }
}
