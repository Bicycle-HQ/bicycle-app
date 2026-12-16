import Base
import Runtime
import KnowledgeBase
import Foundation

extension VoiceRequest {
    /// The output limit is the memory cap; reasoning counts against it, so an answer stopped at the limit is discarded.
    /// The ChatGPT account rejects `max_output_tokens` (HTTP 400), so there the client enforces the cap. Always streamed: required for this ceiling on Anthropic.
    public static func buildMemoryManager(
        credential: VoiceCredential,
        system: String,
        user: String,
        model: String,
        effort: String
    ) throws -> URLRequest {
        switch credential.wireFormat {
        case .anthropicMessages:
            var request = try anthropicSkeleton(credential).urlRequest
            var body = baseBody(.anthropicMessages, model: model)
            body["max_tokens"] = WorkingMemory.maxTokens
            body["system"] = plainSystemBlocks(system, identity: credential.kind == .claudeOAuth)
            body["messages"] = [["role": "user", "content": user]]
            body["thinking"] = ["type": "adaptive"]
            body["output_config"] = ["effort": effort]
            body["stream"] = true
            request.httpBody = try encode(body)
            return request

        case .openAIChatCompletions:
            var request = try chatCompletionsSkeleton(credential).urlRequest
            var body = baseBody(.openAIChatCompletions, model: model)
            body["messages"] = [["role": "system", "content": system], ["role": "user", "content": user]]
            body["stream"] = true
            body.merge(chatCompletionLimit(credential, standard: WorkingMemory.maxTokens,
                                           cerebras: WorkingMemory.maxTokens)) { _, replacement in replacement }
            if let wire = credential.effort.wireValue { body["reasoning_effort"] = wire }
            request.httpBody = try encode(body)
            return request

        case .openAIResponses:
            var request = try openAISkeleton(credential).urlRequest
            var body = baseBody(.openAIResponses, model: model)
            body["instructions"] = system
            body["input"] = user
            body["max_output_tokens"] = WorkingMemory.maxTokens
            body["reasoning"] = ["effort": effort == "max" ? "high" : effort]
            body["stream"] = true
            request.httpBody = try encode(body)
            return request

        case .chatGPTResponses:
            var request = try chatGPTSkeleton().urlRequest
            var body = baseBody(.chatGPTResponses, model: model)
            body["instructions"] = system
            body["input"] = [["role": "user", "content": [["type": "input_text", "text": user]]]]
            body["reasoning"] = ["effort": effort == "max" ? "high" : effort]
            body["stream"] = true
            request.httpBody = try encode(body)
            return request
        }
    }
}
