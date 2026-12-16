import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import KnowledgeBase

/// The owner's voice route is an Inception endpoint (mercury-2.5 at api.inceptionlabs.ai), which takes two
/// request fields nothing else on the chat-completions wire takes, and answers with a usage chunk that says
/// how much of the prompt the prefix cache served.
struct InceptionRouteTests {

    static func context() -> VoiceContext.Assembled {
        VoiceContext.Assembled(prompt: "STABLE\nVOLATILE\n", cacheablePrefixLength: 7, hasFacts: true)
    }

    static func body(_ request: HTTPRequest) throws -> [String: Any] {
        let data = try #require(request.body)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: - Detecting the route

    @Test("an Inception URL is recognised whatever the model is called")
    func inceptionHostIsRecognised() {
        let credential = VoiceCredential(kind: .customAPIKey, token: "k",
                                         baseURL: "https://api.inceptionlabs.ai/v1")
        #expect(credential.isInception)
    }

    @Test("a generic URL stays generic even when its model has a familiar name")
    func familiarModelNameDoesNotChangeTheURLDialect() {
        let credential = VoiceCredential(kind: .customAPIKey, token: "k",
                                         baseURL: "https://gateway.example.com/v1")
        #expect(!credential.isInception)
    }

    @Test("another custom endpoint is not Inception")
    func otherCustomEndpointIsNotInception() {
        let credential = VoiceCredential(kind: .customAPIKey, token: "k",
                                         baseURL: "https://api.groq.com/openai/v1")
        #expect(!credential.isInception)
    }

    @Test("a hosted credential is never Inception, whatever the model string says")
    func hostedCredentialIsNeverInception() {
        let credential = VoiceCredential(kind: .anthropicAPIKey, token: "sk-ant")
        #expect(!credential.isInception)
    }

    // MARK: - The request body

    @Test("a streaming Inception voice turn asks for realtime and a usage chunk")
    func inceptionVoiceTurnCarriesRealtimeAndStreamOptions() throws {
        let request = try VoiceRequest.build(
            credential: VoiceCredential(kind: .customAPIKey, token: "k",
                                        baseURL: "https://api.inceptionlabs.ai/v1"),
            context: Self.context(), utterance: "what changed today?",
            model: "mercury-2.5", streaming: true
        )
        let body = try Self.body(request)
        #expect(body["realtime"] as? Bool == true)
        let options = try #require(body["stream_options"] as? [String: Any])
        #expect(options["include_usage"] as? Bool == true)
    }

    /// `stream_options` describes a stream.
    @Test("a non-streaming Inception turn asks for realtime but no stream options")
    func nonStreamingInceptionTurnOmitsStreamOptions() throws {
        let request = try VoiceRequest.build(
            credential: VoiceCredential(kind: .customAPIKey, token: "k",
                                        baseURL: "https://api.inceptionlabs.ai/v1"),
            context: Self.context(), utterance: "hi", model: "mercury-2.5", streaming: false
        )
        let body = try Self.body(request)
        #expect(body["realtime"] as? Bool == true)
        #expect(body["stream_options"] == nil)
    }

    /// An unknown top-level field is not reliably ignored — plenty of OpenAI-compatible hosts reject one — so
    /// a route we have not identified gets exactly the body it got before.
    @Test("a non-Inception custom endpoint gets neither field")
    func otherCustomEndpointGetsNeitherField() throws {
        let request = try VoiceRequest.build(
            credential: VoiceCredential(kind: .customAPIKey, token: "k",
                                        baseURL: "https://api.groq.com/openai/v1"),
            context: Self.context(), utterance: "hi", model: "mercury-2.5", streaming: true
        )
        let body = try Self.body(request)
        #expect(body["realtime"] == nil)
        #expect(body["stream_options"] == nil)
    }

    @Test("an Anthropic turn gets neither field")
    func anthropicTurnGetsNeitherField() throws {
        let request = try VoiceRequest.build(
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "sk-ant"),
            context: Self.context(), utterance: "hi", streaming: true
        )
        let body = try Self.body(request)
        #expect(body["realtime"] == nil)
        #expect(body["stream_options"] == nil)
    }

    /// The fields belong to the spoken turn.
    @Test("an authoring request over the same Inception credential gets neither field")
    func authoringGetsNeitherField() throws {
        let request = try VoiceRequest.buildPlain(
            credential: VoiceCredential(kind: .customAPIKey, token: "k",
                                        baseURL: "https://api.inceptionlabs.ai/v1"),
            system: "house rules",
            messages: [ConversationMessage(role: .user, text: "write it")],
            model: "mercury-2.5", streaming: true
        )
        let body = try Self.body(request)
        #expect(body["realtime"] == nil)
        #expect(body["stream_options"] == nil)
    }

    // MARK: - The usage chunk

    static func lines(_ text: String) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                continuation.yield(String(line))
            }
            continuation.finish()
        }
    }

    static func deltas(_ text: String) async throws -> [VoiceDelta] {
        var out: [VoiceDelta] = []
        for try await delta in VoiceStream.events(from: lines(text), wireFormat: .openAIChatCompletions) {
            out.append(delta)
        }
        return out
    }

    /// The shape Inception documents: a final chunk with no choices, whose `usage` carries the prefix-cache
    /// count under `prompt_tokens_details.cached_tokens`.
    static let usageStream = """
    data: {"choices":[{"index":0,"delta":{"role":"assistant","content":""}}]}

    data: {"choices":[{"index":0,"delta":{"content":"Hello."}}]}

    data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}

    data: {"choices":[],"usage":{"prompt_tokens":4200,"completion_tokens":31,"prompt_tokens_details":{"cached_tokens":3800}}}

    data: [DONE]

    """

    @Test("the usage chunk is parsed into prompt, completion and cached counts")
    func usageChunkIsParsed() async throws {
        let deltas = try await Self.deltas(Self.usageStream)
        let usage = try #require(deltas.compactMap { delta -> VoiceUsage? in
            if case let .usage(usage) = delta { return usage }
            return nil
        }.first)
        #expect(usage.promptTokens == 4200)
        #expect(usage.completionTokens == 31)
        #expect(usage.cachedTokens == 3800)
        #expect(deltas.contains(.text("Hello.")))
        #expect(deltas.contains(.finished(stopReason: "stop")))
    }

    /// A usage chunk carries no choices, and before this it was reported as an unknown frame — a line in the
    /// empty-response diagnosis for a response that was not empty at all.
    @Test("the usage chunk is not reported as an unknown frame")
    func usageChunkIsNotUnknown() async throws {
        let deltas = try await Self.deltas(Self.usageStream)
        #expect(!deltas.contains { if case .unknown = $0 { return true } else { return false } })
    }

    @Test("a stream with no usage chunk yields no usage event")
    func streamWithoutUsageYieldsNone() async throws {
        let stream = """
        data: {"choices":[{"index":0,"delta":{"content":"Hello."}}]}

        data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}

        data: [DONE]

        """
        let deltas = try await Self.deltas(stream)
        #expect(!deltas.contains { if case .usage = $0 { return true } else { return false } })
        #expect(deltas.contains(.text("Hello.")))
    }

    /// Every field is optional on the wire, and a host that sends a usage object with only the totals must
    /// not be dropped for it.
    @Test("a usage chunk without cache details still reports its totals")
    func usageWithoutCacheDetails() async throws {
        let stream = """
        data: {"choices":[],"usage":{"prompt_tokens":10,"completion_tokens":2}}

        data: [DONE]

        """
        let deltas = try await Self.deltas(stream)
        let usage = try #require(deltas.compactMap { delta -> VoiceUsage? in
            if case let .usage(usage) = delta { return usage }
            return nil
        }.first)
        #expect(usage.promptTokens == 10)
        #expect(usage.completionTokens == 2)
        #expect(usage.cachedTokens == nil)
    }

    // MARK: - The trace line

    @Test("the usage trace line reports the cache hit rate")
    func traceLineReportsCacheHit() {
        let line = VoiceUsage.traceLine(
            VoiceUsage(promptTokens: 4000, completionTokens: 31, cachedTokens: 3000))
        #expect(line == "llm usage: prompt=4000 cached=3000 completion=31 (cache hit 75%)")
    }

    @Test("the usage trace line says n/a for counts the provider withheld")
    func traceLineSaysNotAvailable() {
        let line = VoiceUsage.traceLine(VoiceUsage(promptTokens: 10, completionTokens: 2, cachedTokens: nil))
        #expect(line == "llm usage: prompt=10 cached=n/a completion=2")
    }

    /// A turn whose chunk never arrived still gets a line.
    @Test("a turn with no usage chunk still traces a line")
    func traceLineForAbsentUsage() {
        #expect(VoiceUsage.traceLine(nil) == "llm usage: prompt=n/a cached=n/a completion=n/a")
    }
}
