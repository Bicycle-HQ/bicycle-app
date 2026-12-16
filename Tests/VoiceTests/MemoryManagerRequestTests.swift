import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import KnowledgeBase
@testable import TestSupport

/// The memory manager's request.
struct MemoryManagerRequestTests {

    static func body(_ request: URLRequest) throws -> [String: Any] {
        let data = try #require(request.httpBody)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test("the Anthropic body sets max_tokens 50000, adaptive thinking, the effort and streaming")
    func anthropicBody() throws {
        let request = try VoiceRequest.buildMemoryManager(
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "k"),
            system: "SYSTEM", user: "USER", model: VoiceRequest.memoryManagerDefaultModel, effort: "medium")
        let body = try Self.body(request)
        #expect(request.url?.absoluteString == "https://api.anthropic.com/v1/messages")
        #expect(body["max_tokens"] as? Int == 50_000)
        #expect(body["stream"] as? Bool == true)
        #expect((body["thinking"] as? [String: Any])?["type"] as? String == "adaptive")
        #expect((body["output_config"] as? [String: Any])?["effort"] as? String == "medium")
        #expect(body["model"] as? String == ModelCatalog.Role.memoryManagerClaude)
        #expect(body["tools"] == nil)
        let messages = try #require(body["messages"] as? [[String: Any]])
        #expect(messages.count == 1)
        #expect(messages.first?["content"] as? String == "USER")
        let system = try #require(body["system"] as? [[String: Any]])
        #expect(system.last?["text"] as? String == "SYSTEM")
    }

    @Test("the default model is the Claude memory default (claude-opus-5-5)")
    func defaultModel() {
        #expect(VoiceRequest.memoryManagerDefaultModel == ModelCatalog.Role.memoryManagerClaude)
    }

    @Test("an OAuth credential still leads with the identity block")
    func oauthIdentity() throws {
        let request = try VoiceRequest.buildMemoryManager(
            credential: VoiceCredential(kind: .claudeOAuth, token: "t"),
            system: "SYSTEM", user: "USER", model: "claude-opus-5", effort: "high")
        let system = try #require(try Self.body(request)["system"] as? [[String: Any]])
        #expect(system.first?["text"] as? String == VoiceRequest.claudeCodeIdentity)
        #expect((try Self.body(request)["output_config"] as? [String: Any])?["effort"] as? String == "high")
    }

    @Test("the chat-completions body sets max_completion_tokens 50000, reasoning_effort and streaming")
    func chatBody() throws {
        let request = try VoiceRequest.buildMemoryManager(
            credential: VoiceCredential(kind: .customAPIKey, token: "k", baseURL: "https://example.test/v1",
                                        effort: .high),
            system: "SYSTEM", user: "USER", model: "mercury-2", effort: "medium")
        let body = try Self.body(request)
        #expect(body["max_completion_tokens"] as? Int == 50_000)
        #expect(body["max_tokens"] == nil)
        #expect(body["reasoning_effort"] as? String == "high")
        #expect(body["stream"] as? Bool == true)
        #expect(body["model"] as? String == "mercury-2")
        let messages = try #require(body["messages"] as? [[String: Any]])
        #expect(messages.map { $0["role"] as? String } == ["system", "user"])
    }

    @Test("an endpoint left on its default effort sends no reasoning_effort")
    func chatDefaultEffort() throws {
        let request = try VoiceRequest.buildMemoryManager(
            credential: VoiceCredential(kind: .customAPIKey, token: "k", baseURL: "https://example.test/v1"),
            system: "S", user: "U", model: "m", effort: "medium")
        #expect(try Self.body(request)["reasoning_effort"] == nil)
    }

    @Test("the OpenAI Responses body for gpt-sol sets max_output_tokens 50000, the reasoning effort and streaming")
    func responsesBody() throws {
        let request = try VoiceRequest.buildMemoryManager(
            credential: VoiceCredential(kind: .openAIAPIKey, token: "k"),
            system: "SYSTEM", user: "USER", model: "gpt-5.6-sol", effort: "high")
        let body = try Self.body(request)
        #expect(request.url?.absoluteString == "https://api.openai.com/v1/responses")
        #expect(body["max_output_tokens"] as? Int == 50_000)
        #expect(body["max_tokens"] == nil)
        #expect((body["reasoning"] as? [String: Any])?["effort"] as? String == "high")
        #expect(body["stream"] as? Bool == true)
        #expect(body["store"] as? Bool == false)
        #expect(body["model"] as? String == "gpt-5.6-sol")
        #expect(body["instructions"] as? String == "SYSTEM")
        #expect(body["input"] as? String == "USER")
        #expect(body["tools"] == nil)
    }

    @Test("max effort is sent to the Responses wire as high, its highest documented value")
    func responsesMaxEffort() throws {
        let request = try VoiceRequest.buildMemoryManager(
            credential: VoiceCredential(kind: .openAIAPIKey, token: "k"),
            system: "S", user: "U", model: "gpt-5.6-sol", effort: "max")
        #expect((try Self.body(request)["reasoning"] as? [String: Any])?["effort"] as? String == "high")
    }

    @Test("the ChatGPT account body goes to the wham backend with the Codex memory default (gpt-6-sol), streaming, store false, and no max_output_tokens")
    func chatGPTBody() throws {
        let request = try VoiceRequest.buildMemoryManager(
            credential: VoiceCredential(kind: .chatGPTSubscription, token: ""),
            system: "SYSTEM", user: "USER", model: ModelCatalog.Role.memoryManagerCodex, effort: "max")
        let body = try Self.body(request)
        #expect(request.url?.absoluteString == "https://chatgpt.com/backend-api/wham/responses")
        #expect(body["model"] as? String == ModelCatalog.Role.memoryManagerCodex)
        #expect(body["max_output_tokens"] == nil)
        #expect(body["stream"] as? Bool == true)
        #expect(body["store"] as? Bool == false)
        #expect(body["instructions"] as? String == "SYSTEM")
        #expect((body["reasoning"] as? [String: Any])?["effort"] as? String == "high")
        let input = try #require(body["input"] as? [[String: Any]])
        #expect(input.first?["role"] as? String == "user")
        let content = try #require(input.first?["content"] as? [[String: Any]])
        #expect(content.first?["type"] as? String == "input_text")
        #expect(content.first?["text"] as? String == "USER")
    }

    @Test("a ChatGPT stream that passes 200,000 characters is cancelled and reads as truncated")
    func chatGPTCharacterCap() async throws {
        let terminated = TerminationFlag()
        let chunk = String(repeating: "x", count: 10_000)
        let delta = #"data: {"type":"response.output_text.delta","delta":"\#(chunk)"}"#
        let lines = AsyncThrowingStream<String, Error> { continuation in
            continuation.onTermination = { _ in terminated.set() }
            // Never finished: only the cap can end the read.
            for _ in 0..<30 { continuation.yield(delta); continuation.yield("") }
        }
        let result = await MemoryManagerCall.read(lines: lines, wireFormat: .chatGPTResponses, provider: "chatgpt.com",
                                                characterCap: WorkingMemory.maxRenderedCharacters)
        let reply = try result.get()
        #expect(reply.stopReason == MemoryManagerCall.characterCapStopReason)
        #expect(MemoryManagerCall.isTruncated(stopReason: reply.stopReason))
        #expect(await waitUntil { terminated.isSet })
    }

    @Test("a stop at the output limit reads as truncated on every wire, and a clean stop does not")
    func truncation() {
        #expect(MemoryManagerCall.isTruncated(stopReason: "max_tokens"))
        #expect(MemoryManagerCall.isTruncated(stopReason: "length"))
        #expect(MemoryManagerCall.isTruncated(stopReason: "max_output_tokens"))
        #expect(!MemoryManagerCall.isTruncated(stopReason: "end_turn"))
        #expect(!MemoryManagerCall.isTruncated(stopReason: "stop"))
        #expect(!MemoryManagerCall.isTruncated(stopReason: "completed"))
        #expect(!MemoryManagerCall.isTruncated(stopReason: nil))
    }

    @Test("a Responses stream that ends incomplete at the output limit finishes with max_output_tokens")
    func responsesIncompleteStream() async throws {
        let text = """
        event: response.output_text.delta
        data: {"type":"response.output_text.delta","delta":"<disk>"}

        event: response.incomplete
        data: {"type":"response.incomplete","response":{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"usage":{"input_tokens":900,"output_tokens":50000}}}

        """
        let lines = AsyncThrowingStream<String, Error> { continuation in
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) { continuation.yield(String(line)) }
            continuation.finish()
        }
        var events: [VoiceDelta] = []
        for try await event in VoiceStream.events(from: lines, wireFormat: .openAIResponses) { events.append(event) }
        #expect(events.last == .finished(stopReason: "max_output_tokens"))
        #expect(MemoryManagerCall.isTruncated(stopReason: "max_output_tokens"))

        let usage = MemoryManagerCall.usage(fromSSE: text.split(separator: "\n").map(String.init))
        #expect(usage.input == 900)
        #expect(usage.output == 50_000)
    }

    @Test("usage is read from the Anthropic stream's message_start and message_delta")
    func anthropicUsage() {
        let lines = [
            "event: message_start",
            #"data: {"type":"message_start","message":{"usage":{"input_tokens":100,"cache_read_input_tokens":20,"cache_creation_input_tokens":5,"output_tokens":1}}}"#,
            "event: message_delta",
            #"data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":4321}}"#,
        ]
        let usage = MemoryManagerCall.usage(fromSSE: lines)
        #expect(usage.input == 125)
        #expect(usage.output == 4321)
    }

    @Test("usage is read from a chat-completions chunk that carries it, and is nil when none does")
    func chatUsage() {
        let lines = [
            #"data: {"choices":[{"delta":{"content":"x"}}]}"#,
            #"data: {"choices":[],"usage":{"prompt_tokens":7,"completion_tokens":9}}"#,
            "data: [DONE]",
        ]
        let usage = MemoryManagerCall.usage(fromSSE: lines)
        #expect(usage.input == 7)
        #expect(usage.output == 9)
        let none = MemoryManagerCall.usage(fromSSE: [#"data: {"choices":[{"delta":{"content":"x"}}]}"#])
        #expect(none.input == nil && none.output == nil)
    }
}

final class TerminationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}
