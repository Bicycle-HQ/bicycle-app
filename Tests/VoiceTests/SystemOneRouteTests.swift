import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Decide

// Bicycle Cloud sends every System One call to Bicycle's System One; your own endpoint sends every call to
// the saved URL, with the saved model and the Keychain key as a bearer.

/// Records every request and answers with a scripted status and body.
final class SystemOneStub: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [URLRequest] = []
    private let status: Int
    private let body: String

    init(status: Int = 200, body: String = SystemOneStub.validTurnAnswers) {
        self.status = status
        self.body = body
    }

    var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return recorded }

    private func record(_ request: URLRequest) { lock.lock(); recorded.append(request); lock.unlock() }

    var transport: SystemOneTransport {
        { [self] request in
            record(request)
            return (Data(body.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    static let validTurnAnswers = #"""
    {"answers":{"turn_kind":{"choice":"respond","confidence":0.9},"task_specified":{"noul":0.95},"context_coverage":{"choice":"complete","confidence":0.8},"request_intelligible":{"noul":0.97},"needs_work":{"noul":0.1},"answer_size":{"score":1.2,"confidence":0.6}}}
    """#
}

final class FallbackCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.lock(); value += 1; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
}

@Suite("System One route (VOI-210)")
struct SystemOneRouteTests {
    static let input = VoiceTurnRoutingInput(utterance: "What does the parser do?", messages: [],
                                             availableContext: "")

    static func body(_ request: URLRequest) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
    }

    static func turn(_ client: SystemOneClient, fallback: FallbackCounter)
        async throws -> (value: JevAnswers, source: SystemOneClient.Source) {
        try await client.decide(
            kind: "turn", state: VoiceTurnAnswers.turnState(input),
            questions: VoiceTurnAnswers.questions(.final, for: input), timeout: 15,
            decode: { try VoiceTurnAnswers.turnAnswers($0) },
            fallback: {
                fallback.increment()
                return voiceFallbackAnswers
            })
    }

    static let voiceFallbackAnswers = JevAnswers(turnKind: .init(.respond, confidence: 0.5), needsWork: 0.01)

    @Test("own endpoint: the turn router posts to the saved URL with the saved model and the key as bearer")
    func ownEndpointRequest() async throws {
        let endpoint = try #require(SystemOneRoute.resolve(
            route: .ownEndpoint, customEndpoint: " https://jev.mine.example/v1/systemone ",
            customModel: " my-jev ", customKey: " sk-mine "))
        let stub = SystemOneStub()
        let client = SystemOneClient(endpoint: { endpoint }, transport: stub.transport)
        let result = try await Self.turn(client, fallback: FallbackCounter())
        #expect(result.source == .jev)
        let request = try #require(stub.requests.first)
        #expect(stub.requests.count == 1)
        #expect(request.url?.absoluteString == "https://jev.mine.example/v1/systemone")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-mine")
        let body = try Self.body(request)
        #expect(body["model"] as? String == "my-jev")
        #expect((body["questions"] as? [String: Any])?["turn_kind"] != nil)
        #expect((body["questions"] as? [String: Any])?["needs_work"] != nil)
        #expect(result.value.turnKind?.value == .respond)
        #expect(result.value.needsWork == 0.1)
    }

    @Test("a reply in the legacy shape is rejected: the voice model decides and the route is marked down")
    func legacyReplyFallsBack() async throws {
        let endpoint = JevEndpoint(url: URL(string: "https://jev.mine.example/v1/systemone")!, model: "m", token: nil)
        let stub = SystemOneStub(body: #"{"answers":{"turn_type":{"choice":"control","confidence":0.9},"should_respond":{"noul":0.9},"background_session_required":{"noul":0.2}}}"#)
        let client = SystemOneClient(endpoint: { endpoint }, transport: stub.transport)
        let fallback = FallbackCounter()
        let result = try await Self.turn(client, fallback: fallback)
        #expect(result.source == .fallback)
        #expect(result.value == Self.voiceFallbackAnswers)
        #expect(!client.isAvailable)
    }

    @Test("Bicycle Cloud goes to Bicycle Cloud's System One whatever the voice route, with no key and no TypeSafe URL")
    func bicycleCloudRequest() async throws {
        // The resolver takes no voice route at all: a custom voice endpoint or a Claude voice route cannot
        // change where decisions go.
        let endpoint = try #require(SystemOneRoute.resolve(
            route: .bicycleCloud, customEndpoint: "https://jev.mine.example/v1/systemone",
            customModel: "my-jev", customKey: "sk-mine"))
        #expect(endpoint.url.absoluteString == FastMode.systemOneURL)
        #expect(endpoint.token == nil)
        let stub = SystemOneStub()
        _ = try await Self.turn(SystemOneClient(endpoint: { endpoint }, transport: stub.transport),
                                fallback: FallbackCounter())
        let request = try #require(stub.requests.first)
        #expect(request.url?.absoluteString == FastMode.systemOneURL)
        #expect(request.url?.host?.contains("typesafe") != true)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(try Self.body(request)["model"] as? String == SystemOneRoute.bicycleModel)
    }

    @Test("own endpoint failure: the voice model decides, System One is down for 30 s, nothing else is called")
    func ownEndpointFailureFallsBack() async throws {
        let endpoint = try #require(SystemOneRoute.resolve(
            route: .ownEndpoint, customEndpoint: "https://jev.mine.example/v1/systemone",
            customModel: "my-jev", customKey: "sk-mine"))
        let stub = SystemOneStub(status: 503, body: "down")
        let client = SystemOneClient(endpoint: { endpoint }, transport: stub.transport)
        let fallback = FallbackCounter()
        let first = try await Self.turn(client, fallback: fallback)
        let second = try await Self.turn(client, fallback: fallback)
        #expect(first.source == .fallback)
        #expect(second.source == .fallback)
        #expect(fallback.count == 2)
        #expect(stub.requests.count == 1)
        #expect(stub.requests.allSatisfy { $0.url?.host == "jev.mine.example" })
        #expect(!client.isAvailable)
    }

    @Test("Bicycle Cloud failure falls back to the voice model instead of throwing")
    func bicycleFailureFallsBack() async throws {
        let endpoint = try #require(SystemOneRoute.resolve(
            route: .bicycleCloud, customEndpoint: "", customModel: "", customKey: nil))
        let stub = SystemOneStub(status: 500, body: "boom")
        let fallback = FallbackCounter()
        let result = try await Self.turn(SystemOneClient(endpoint: { endpoint }, transport: stub.transport),
                                         fallback: fallback)
        #expect(result.source == .fallback)
        #expect(result.value == Self.voiceFallbackAnswers)
        #expect(fallback.count == 1)
    }

    @Test("a route changed in Settings applies from the next call")
    func routeChangeAppliesNextCall() async throws {
        final class Route: @unchecked Sendable {
            private let lock = NSLock()
            private var stored: JevEndpoint?
            var value: JevEndpoint? {
                get { lock.lock(); defer { lock.unlock() }; return stored }
                set { lock.lock(); stored = newValue; lock.unlock() }
            }
        }
        let route = Route()
        route.value = SystemOneRoute.resolve(route: .bicycleCloud, customEndpoint: "", customModel: "", customKey: nil)
        let stub = SystemOneStub()
        let client = SystemOneClient(endpoint: { route.value }, transport: stub.transport)
        _ = try await Self.turn(client, fallback: FallbackCounter())
        route.value = SystemOneRoute.resolve(route: .ownEndpoint, customEndpoint: "https://jev.mine.example/v1/systemone",
                                             customModel: "my-jev", customKey: nil)
        _ = try await Self.turn(client, fallback: FallbackCounter())
        #expect(stub.requests.map { $0.url?.absoluteString } == [FastMode.systemOneURL,
                                                                  "https://jev.mine.example/v1/systemone"])
        #expect(stub.requests.last?.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test("own endpoint: plain http only on this Mac, https anywhere, URL posted as typed")
    func ownEndpointSchemes() throws {
        let local = try #require(SystemOneRoute.resolve(route: .ownEndpoint, customEndpoint: "http://localhost:8000/v1/systemone",
                                                         customModel: "m", customKey: nil))
        #expect(local.url.absoluteString == "http://localhost:8000/v1/systemone")
        #expect(SystemOneRoute.resolve(route: .ownEndpoint, customEndpoint: "http://127.0.0.1:8000/jev",
                                       customModel: "m", customKey: nil) != nil)
        #expect(SystemOneRoute.resolve(route: .ownEndpoint, customEndpoint: "http://[::1]:8000/jev",
                                       customModel: "m", customKey: nil) != nil)
        #expect(SystemOneRoute.resolve(route: .ownEndpoint, customEndpoint: "http://jev.mine.example/v1/systemone",
                                       customModel: "m", customKey: nil) == nil)
        let problem = try #require(SystemOneRoute.endpointProblem("http://jev.mine.example/v1/systemone"))
        #expect(problem.contains("localhost"))
        #expect(SystemOneRoute.endpointProblem("https://jev.mine.example/anything") == nil)
    }

    // MARK: - Test connection

    @Test("test connection accepts a valid turn-router answer")
    func connectionCheckAcceptsValid() {
        let outcome = SystemOneConnectionCheck.judge(status: 200, data: Data(SystemOneStub.validTurnAnswers.utf8),
                                                     milliseconds: 212)
        #expect(outcome == .success(milliseconds: 212))
    }

    @Test("test connection rejects an answer with no needs_work")
    func connectionCheckRejectsMissingAnswer() {
        let body = #"{"answers":{"turn_kind":{"choice":"control","confidence":0.9}}}"#
        let outcome = SystemOneConnectionCheck.judge(status: 200, data: Data(body.utf8), milliseconds: 90)
        guard case let .failure(message) = outcome else { Issue.record("expected a failure, got \(outcome)"); return }
        #expect(message.contains("needs_work"))
    }

    @Test("test connection rejects a score outside 0 to 1")
    func connectionCheckRejectsScoreOutOfRange() {
        let body = SystemOneStub.validTurnAnswers.replacingOccurrences(of: #""noul":0.95"#, with: #""noul":1.4"#)
        let outcome = SystemOneConnectionCheck.judge(status: 200, data: Data(body.utf8), milliseconds: 90)
        guard case let .failure(message) = outcome else { Issue.record("expected a failure, got \(outcome)"); return }
        #expect(message.contains("task_specified"))
        #expect(message.contains("1.4"))
    }
}
