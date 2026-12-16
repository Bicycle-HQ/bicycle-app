import Foundation
import Testing
@testable import Base
@testable import Runtime

/// The fourth wire format, and the credential that selects it. The fixtures these read are named
/// `-UNVERIFIED` on purpose, the same discipline `VoiceStreamTests` applies to the OpenAI Responses captures:
/// there is no Inception credential on the machine that wrote them, so they encode a belief about the wire
/// format rather than the format itself.
struct AuthoringRouteTransportTests {

    static func body(_ request: HTTPRequest) throws -> [String: Any] {
        let data = try #require(request.body)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    static func custom(
        _ token: String = "sk-inception-test",
        baseURL: String = "https://api.inceptionlabs.ai"
    ) -> VoiceCredential {
        VoiceCredential(kind: .customAPIKey, token: token, baseURL: baseURL)
    }

    // MARK: - The credential

    @Test("a custom API key selects chat completions and carries its host")
    func customCredentialSelectsChatCompletions() {
        let credential = Self.custom()
        #expect(credential.wireFormat == .openAIChatCompletions)
        #expect(credential.baseURL == "https://api.inceptionlabs.ai")
    }

    /// The three hosted routes have exactly one endpoint each, so a base URL on them would be a second source
    /// of truth for a fact the wire format already settles.
    @Test("the hosted routes carry no base URL")
    func hostedRoutesCarryNoBaseURL() {
        #expect(VoiceCredential(kind: .claudeOAuth, token: "t").baseURL == nil)
        #expect(VoiceCredential(kind: .anthropicAPIKey, token: "t").baseURL == nil)
        #expect(VoiceCredential(kind: .openAIAPIKey, token: "t").baseURL == nil)
        #expect(VoiceCredential(kind: .chatGPTSubscription, token: "t").baseURL == nil)
    }

    /// `description` is what ends up in logs, in `storeErrors` and in crash reports.
    @Test("description renders the host and never the token")
    func descriptionHidesTheToken() {
        let text = Self.custom("sk-inception-live-DO-NOT-LOG").description
        #expect(!text.contains("sk-inception-live-DO-NOT-LOG"))
        #expect(text.contains("api.inceptionlabs.ai"))
    }

    // MARK: - The request

    @Test("a chat completions request posts to the resolved endpoint with a bearer")
    func chatCompletionsRequestTargetsTheEndpoint() throws {
        let request = try VoiceRequest.buildPlain(
            credential: Self.custom(),
            system: "HOUSE RULES",
            messages: [ConversationMessage(role: .user, text: "write the document")],
            model: "mercury-2.5", streaming: true
        )
        #expect(request.url.absoluteString == "https://api.inceptionlabs.ai/v1/chat/completions")
        #expect(request.method == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-inception-test")
    }

    /// The shape difference that makes this a separate builder rather than a flag on the Responses one: chat
    /// completions has no `instructions` field, so the system prompt is the first message.
    @Test("the system prompt is the first message, not an instructions field")
    func systemPromptIsTheFirstMessage() throws {
        let request = try VoiceRequest.buildPlain(
            credential: Self.custom(),
            system: "HOUSE RULES",
            messages: [ConversationMessage(role: .user, text: "explain the change")],
            model: "mercury-2.5", streaming: true
        )
        let body = try Self.body(request)
        #expect(body["instructions"] == nil)
        #expect(body["model"] as? String == "mercury-2.5")
        #expect(body["stream"] as? Bool == true)

        let messages = try #require(body["messages"] as? [[String: String]])
        #expect(messages.count == 2)
        #expect(messages[0]["role"] == "system")
        #expect(messages[0]["content"] == "HOUSE RULES")
        #expect(messages[1]["role"] == "user")
        #expect(messages[1]["content"] == "explain the change")
    }

    /// The authoring path advertises no tools on any format, for the reason `AuthoringRunner`'s header gives:
    /// a tool vocabulary on a document request is an invitation to answer with a tool call instead.
    @Test("a chat completions authoring request advertises no tools")
    func chatCompletionsAuthoringRequestHasNoTools() throws {
        let request = try VoiceRequest.buildPlain(
            credential: Self.custom(),
            system: "HOUSE RULES",
            messages: [ConversationMessage(role: .user, text: "write it")],
            model: "mercury-2.5", streaming: true
        )
        #expect(try Self.body(request)["tools"] == nil)
    }

    /// Pasting a provider's documented URL has to work whichever half they copied, because both halves are
    /// what providers print.
    @Test("a base URL already carrying the path is not doubled")
    func baseURLWithPathIsNotDoubled() throws {
        let request = try VoiceRequest.buildPlain(
            credential: Self.custom(baseURL: "https://api.inceptionlabs.ai/v1/chat/completions"),
            system: "R", messages: [ConversationMessage(role: .user, text: "x")],
            model: "mercury-2.5", streaming: true
        )
        #expect(request.url.absoluteString == "https://api.inceptionlabs.ai/v1/chat/completions")
    }

    /// The three shapes providers actually print.
    @Test("a root already carrying the version segment is not given a second one")
    func versionedRootIsNotDoubled() throws {
        let request = try VoiceRequest.buildPlain(
            credential: Self.custom(baseURL: "https://api.inceptionlabs.ai/v1"),
            system: "R", messages: [ConversationMessage(role: .user, text: "x")],
            model: "mercury-2.5", streaming: true
        )
        #expect(request.url.absoluteString == "https://api.inceptionlabs.ai/v1/chat/completions")
    }

    @Test("a base URL with no scheme is refused rather than guessed at")
    func malformedBaseURLThrows() {
        #expect(throws: (any Error).self) {
            try VoiceRequest.buildPlain(
                credential: Self.custom(baseURL: "api.inceptionlabs.ai"),
                system: "R", messages: [ConversationMessage(role: .user, text: "x")],
                model: "mercury-2.5", streaming: true
            )
        }
    }

    // MARK: - The stream

    static func collect(fixture name: String) async throws -> [VoiceDelta] {
        let text = try VoiceStreamTests.fixtureText(name)
        var out: [VoiceDelta] = []
        for try await event in VoiceStream.events(from: VoiceStreamTests.lineStream(text),
                                                  wireFormat: .openAIChatCompletions) {
            out.append(event)
        }
        return out
    }

    @Test("chat completions: content deltas arrive in order and the stream finishes")
    func chatCompletionsTextDeltas() async throws {
        let events = try await Self.collect(fixture: "chat-completions-text-UNVERIFIED")
        let text = events.compactMap { if case let .text(t) = $0 { return t } else { return nil } }

        // Incremental, not one block at the end: the island renders what has arrived, so a parser that
        // buffered would make the whole feature look like it does not stream.
        #expect(text.count == 3)
        #expect(text.joined() == "root = Card([header])\nSPOKEN: It is on the canvas.")

        // The empty opening delta carries a role and no content.
        #expect(!text.contains(""))
    }

    /// `finish_reason` has to reach `.finished`, or `AuthoringRunner` cannot tell a truncated document from a
    /// tidy one — which is the whole reason `VoiceDelta.finished` carries a reason at all.
    @Test("a clean stop and a truncation are told apart by their finish reason")
    func finishReasonReachesTheDelta() async throws {
        let clean = try await Self.collect(fixture: "chat-completions-text-UNVERIFIED")
        #expect(clean.last == .finished(stopReason: "stop"))

        let truncated = try await Self.collect(fixture: "chat-completions-truncated-UNVERIFIED")
        #expect(truncated.last == .finished(stopReason: "length"))
    }

    /// The shape the real transport delivers.
    @Test("a stream with no blank lines and no event lines still yields its text")
    func linesWithoutFrameBoundariesStillParse() async throws {
        let raw = try VoiceStreamTests.fixtureText("chat-completions-text-UNVERIFIED")
        let dense = raw.split(separator: "\n").filter { !$0.isEmpty }.map(String.init)

        var events: [VoiceDelta] = []
        let stream = AsyncThrowingStream<String, Error> { continuation in
            for line in dense { continuation.yield(line) }
            continuation.finish()
        }
        for try await event in VoiceStream.events(from: stream, wireFormat: .openAIChatCompletions) {
            events.append(event)
        }

        let text = events.compactMap { if case let .text(t) = $0 { return t } else { return nil } }
        #expect(text.joined() == "root = Card([header])\nSPOKEN: It is on the canvas.")
        #expect(events.last == .finished(stopReason: "stop"))
    }

    /// A wrong model id is the most likely first failure on a free-text box, and the provider's own sentence
    /// is the only useful thing to show.
    @Test("a provider error is surfaced verbatim")
    func providerErrorIsSurfacedVerbatim() async throws {
        let events = try await Self.collect(fixture: "chat-completions-error-UNVERIFIED")
        #expect(events.contains(.providerError("model `mercury-9` does not exist")))
    }
}
