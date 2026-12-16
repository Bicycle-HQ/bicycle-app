import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import KnowledgeBase
@testable import Work

/// The `ModelCalling` port and its one production client.
struct ModelCallingTests {

    /// Recorded from `Tests/Fixtures/sse/anthropic-text.txt` before the move: three `text_delta` events, 145
    /// characters, `end_turn`, 733 input tokens on `message_start` and 35 output tokens on `message_delta`.
    static let recordedChunks = 3
    static let recordedCharacters = 145
    static let recordedPrefix = "The OutcomeCoordinator correlates Stop events to dispatched turns"

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReplayProtocol.self]
        return URLSession(configuration: configuration)
    }

    static func client() -> HTTPModelClient {
        HTTPModelClient(session: session(), traceComponent: "working-memory.http")
    }

    static func call(_ path: String, authorize: ModelCall.Authorize? = nil,
                     wireFormat: VoiceCredential.WireFormat = .anthropicMessages,
                     characterCap: Int? = WorkingMemory.maxRenderedCharacters) -> ModelCall {
        let request = HTTPRequest(url: URL(string: "https://replay.test/\(path)")!, method: "POST")
        return ModelCall(request: request, wireFormat: wireFormat, authorize: authorize, characterCap: characterCap)
    }

    /// What `VoiceStream.events` reads from the fixture: the text chunks in order, and the stop reason.
    static func voiceStreamReading() async throws -> (chunks: [String], stop: String?) {
        let text = try ReplayProtocol.fixture("anthropic-text")
        let lines = AsyncThrowingStream<String, Error> { continuation in
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                continuation.yield(String(line))
            }
            continuation.finish()
        }
        var chunks: [String] = []
        var stop: String?
        for try await delta in VoiceStream.events(from: lines, wireFormat: .anthropicMessages) {
            switch delta {
            case let .text(chunk): chunks.append(chunk)
            case let .finished(reason): stop = reason
            default: break
            }
        }
        return (chunks, stop)
    }

    @Test("the client's reply is the text VoiceStream reads from the same body, in order, then its stop reason")
    func replyMatchesVoiceStream() async throws {
        let expected = try await Self.voiceStreamReading()
        #expect(expected.chunks.count == Self.recordedChunks)

        let reply = try await Self.client().call(Self.call("anthropic-text")).get()

        #expect(reply.text == expected.chunks.joined())
        #expect(reply.text.count == Self.recordedCharacters)
        #expect(reply.text.hasPrefix(Self.recordedPrefix))
        #expect(reply.stopReason == expected.stop)
        #expect(reply.stopReason == "end_turn")
        #expect(reply.inputTokens == 733)
        #expect(reply.outputTokens == 35)
    }

    @Test("a non-200 is .http with the body, trimmed")
    func non200IsHTTP() async {
        let result = await Self.client().call(Self.call("status-529"))
        #expect(result == .failure(.http(status: 529, body: #"{"type":"error","error":{"type":"overloaded_error"}}"#)))
    }

    @Test("an error frame from the content filter is .refused, naming the host")
    func contentFilterIsRefused() async {
        let result = await Self.client().call(Self.call("content-filter"))
        #expect(result == .failure(.refused(provider: "replay.test", message: "blocked")))
    }

    @Test("the authorise hook's change reaches the wire, and its failure sends nothing")
    func authorizeReachesTheWire() async throws {
        let granted: ModelCall.Authorize = { $0.setValue("Bearer granted", forHTTPHeaderField: "Authorization") }
        let reply = try await Self.client().call(Self.call("needs-auth", authorize: granted)).get()
        #expect(reply.stopReason == "end_turn")

        let unauthorised = await Self.client().call(Self.call("needs-auth"))
        #expect(unauthorised == .failure(.http(status: 401, body: "no bearer")))

        struct NotConnected: LocalizedError { var errorDescription: String? { "not connected" } }
        let refused: ModelCall.Authorize = { _ in throw NotConnected() }
        let failed = await Self.client().call(Self.call("needs-auth", authorize: refused))
        #expect(failed == .failure(.transport("not connected")))
    }

    @Test("the character cap is the call's: a ChatGPT stream past it is cut, and without one it is read to the end")
    func characterCapIsPerCall() async throws {
        let capped = try await Self.client().call(
            Self.call("chatgpt-text", wireFormat: .chatGPTResponses, characterCap: 8)).get()
        #expect(capped.text == "xxxxxxxxxx")
        #expect(capped.stopReason == MemoryManagerCall.characterCapStopReason)

        let whole = try await Self.client().call(
            Self.call("chatgpt-text", wireFormat: .chatGPTResponses, characterCap: nil)).get()
        #expect(whole.text == String(repeating: "x", count: 30))
        #expect(whole.stopReason == "completed")
    }
}

/// Answers by path, with no state: `anthropic-text` replays the fixture, `status-529` an overload,
/// `content-filter` an error frame, and `needs-auth` the fixture only when a bearer is attached.
final class ReplayProtocol: URLProtocol {

    static func fixture(_ name: String) throws -> String {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: dir.appendingPathComponent("Package.swift").path) {
            let parent = dir.deletingLastPathComponent()
            guard parent != dir else { throw CocoaError(.fileNoSuchFile) }
            dir = parent
        }
        return try String(contentsOf: dir.appendingPathComponent("Tests/Fixtures/sse/\(name).txt"), encoding: .utf8)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let (status, body): (Int, String)
        switch request.url?.lastPathComponent {
        case "anthropic-text":
            (status, body) = (200, (try? Self.fixture("anthropic-text")) ?? "")
        case "status-529":
            (status, body) = (529, #"{"type":"error","error":{"type":"overloaded_error"}}"# + "\n")
        case "content-filter":
            (status, body) = (200, "event: error\n"
                + #"data: {"type":"error","error":{"type":"content_filter_error","message":"blocked"}}"# + "\n\n")
        case "chatgpt-text":
            let delta = #"data: {"type":"response.output_text.delta","delta":"xxxxxxxxxx"}"#
            let event = "event: response.output_text.delta"
            (status, body) = (200, [event, delta, "", event, delta, "", event, delta, "",
                                    "event: response.completed",
                                    #"data: {"type":"response.completed","response":{"status":"completed"}}"#, ""]
                .joined(separator: "\n"))
        case "needs-auth":
            if request.value(forHTTPHeaderField: "Authorization") == "Bearer granted" {
                (status, body) = (200, (try? Self.fixture("anthropic-text")) ?? "")
            } else {
                (status, body) = (401, "no bearer")
            }
        default:
            (status, body) = (404, "")
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
