import Foundation
import Synchronization
import Base
import KnowledgeBase

/// The web's board embedder: Bicycle Cloud's `POST /v1/embeddings`, the Mac's Granite model and
/// vector revision. A late or failed query is dropped and keyword search answers. After
/// `failureLimit` misses in a row it reports not ready for `backOff`; a 503 counts as a miss.
/// `vector(for:)` returns nil: a network call cannot answer synchronously.
final class CloudBoardEmbedder: BoardTextEmbedding, Sendable {
    /// `granite_embedder.VECTOR_REVISION`, the Mac's `GraniteEmbedder.revision`.
    static let vectorRevision = "granite-97m-multilingual-r2-int8-536a9f241cb3-cls"
    static let failureLimit = 3
    static let backOff: Duration = .seconds(60)
    /// The endpoint takes at most 64 inputs per request.
    static let batchSize = 32

    private struct State {
        var misses = 0
        var pausedUntil: ContinuousClock.Instant?
    }

    private let http: any HTTPClient
    private let base: @Sendable () -> String
    private let trace: @Sendable (String) -> Void
    private let state = Mutex(State())

    init(http: any HTTPClient, base: @escaping @Sendable () -> String,
         trace: @escaping @Sendable (String) -> Void = { Trace.line($0) }) {
        self.http = http
        self.base = base
        self.trace = trace
    }

    var revision: String { Self.vectorRevision }

    var isReady: Bool {
        state.withLock { state in
            guard let until = state.pausedUntil else { return true }
            if ContinuousClock.now < until { return false }
            state.pausedUntil = nil
            return true
        }
    }

    func prepare() -> Bool { true }

    func vector(for text: String) throws -> [Float]? { nil }

    func queryVector(for text: String, within budget: Duration) async -> [Float]? {
        let started = ContinuousClock.now
        let outcome: String
        var vector: [Float]?
        do {
            vector = try await withThrowingTaskGroup(of: [Float]?.self) { group in
                group.addTask { try await self.embed([text]).first ?? nil }
                group.addTask {
                    try await Task.sleep(for: budget)
                    throw Timeout()
                }
                defer { group.cancelAll() }
                return try await group.next() ?? nil
            }
            outcome = vector == nil ? "empty" : "vector"
        } catch is Timeout {
            outcome = "timeout"
        } catch {
            outcome = "error"
            trace("board embedder query failed — \(error.localizedDescription)")
        }
        let paused = record(success: vector != nil)
        trace("board embedder query outcome=\(outcome) ms=\(BoardRetrievalTiming.ms(ContinuousClock.now - started))"
              + (paused ? " paused=\(Self.backOff)" : ""))
        return vector
    }

    /// One vector per text, in order; nil for a text the model gave none.
    func embed(_ texts: [String]) async throws -> [[Float]?] {
        guard !texts.isEmpty else { return [] }
        var request = HTTPRequest(url: try url(), method: "POST")
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.body = try JSONEncoder().encode(["input": texts])
        let response = try await http.send(request)
        guard response.status == 200 else {
            throw CloudBoardStore.Failure(what: "embeddings", status: response.status,
                                          body: String(decoding: response.body, as: UTF8.self))
        }
        struct Wire: Decodable {
            struct Row: Decodable { var index: Int; var embedding: [Float] }
            var revision: String
            var data: [Row]
        }
        let wire = try JSONDecoder().decode(Wire.self, from: response.body)
        guard wire.revision == Self.vectorRevision else {
            throw CloudBoardStore.Failure(what: "embeddings revision", status: 0, body: wire.revision)
        }
        var out = [[Float]?](repeating: nil, count: texts.count)
        for row in wire.data where out.indices.contains(row.index) && !row.embedding.isEmpty {
            out[row.index] = row.embedding
        }
        return out
    }

    private struct Timeout: Error {}

    /// Counts a miss or clears the count; true when this miss starts a pause.
    private func record(success: Bool) -> Bool {
        state.withLock { state in
            guard !success else {
                state.misses = 0
                return false
            }
            state.misses += 1
            guard state.misses >= Self.failureLimit else { return false }
            state.misses = 0
            state.pausedUntil = ContinuousClock.now + Self.backOff
            return true
        }
    }

    /// `<origin>/v1/embeddings`, on the cloud origin the model calls use.
    private func url() throws -> URL {
        var origin = base().trimmingCharacters(in: .whitespacesAndNewlines)
        while origin.hasSuffix("/") { origin.removeLast() }
        if origin.hasSuffix("/v1") { origin.removeLast(3) }
        guard let url = URL(string: origin + "/v1/embeddings") else {
            throw CloudBoardStore.Failure(what: "embeddings url", status: 0, body: origin)
        }
        return url
    }
}
