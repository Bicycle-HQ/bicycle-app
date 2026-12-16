import Base
import Foundation

extension VoiceRequest {
    /// Reasoning shares this budget; too small a ceiling gives `stop=max_tokens` with no text (Inception advises ≥3,000).
    public static let chatCompletionsVoiceMaxTokens = 4096

    /// Anthropic only: no reasoning comes out of it. Chat completions uses `chatCompletionsVoiceMaxTokens`.
    public static let classifierMaxTokens = 300

    /// `temperature` is sent only where every model on the wire accepts it; Responses reasoning models reject it.
    public static func buildClassifierRequest(
        credential: VoiceCredential,
        model: String,
        instructions: String,
        message: String,
        maxTokens: Int? = nil,
        temperature: Double? = nil,
        purpose: String? = nil
    ) throws -> HTTPRequest {
        let limit = maxTokens ?? classifierMaxTokens
        switch credential.wireFormat {
        case .anthropicMessages:
            var request = try anthropicSkeleton(credential)
            var body = baseBody(.anthropicMessages, model: model)
            body["max_tokens"] = limit
            if let temperature { body["temperature"] = temperature }
            body["system"] = instructions
            body["messages"] = [["role": "user", "content": message]]
            body["stream"] = true
            request.body = try encode(body)
            return request

        case .openAIResponses:
            var request = try openAISkeleton(credential)
            var body = baseBody(.openAIResponses, model: model)
            body["instructions"] = instructions
            body["input"] = message
            body["stream"] = true
            request.body = try encode(body)
            return request

        case .chatGPTResponses:
            var request = try chatGPTSkeleton()
            var body = baseBody(.chatGPTResponses, model: model)
            body["instructions"] = instructions
            body["input"] = [["role": "user", "content": [["type": "input_text", "text": message]]]]
            body["stream"] = true
            request.body = try encode(body)
            return request

        case .openAIChatCompletions:
            var request = try chatCompletionsSkeleton(credential)
            // Bicycle Cloud per-purpose switch: a writing job asks for the author slot. Nil keeps the body unchanged.
            let slot = BicycleCloudModels.slot(credential: credential, model: model,
                                               purpose: purpose ?? ModelTrace.purpose ?? "classifier")
            var body = baseBody(.openAIChatCompletions, model: slot?.model ?? model)
            body["messages"] = [
                ["role": "system", "content": instructions],
                ["role": "user", "content": message],
            ]
            body["stream"] = true
            // The voice ceiling is a floor; a job that asks for more gets it.
            body.merge(chatCompletionLimit(credential, standard: max(chatCompletionsVoiceMaxTokens, maxTokens ?? 0),
                                           cerebras: limit)) { _, replacement in replacement }
            if let slot {
                if let effort = slot.effort {
                    body["reasoning_effort"] = effort.rawValue
                } else if let temperature {
                    body["temperature"] = temperature
                }
            } else if let effort = credential.effort.wireValue {
                body["reasoning_effort"] = effort
            } else if let temperature {
                body["temperature"] = temperature
            }
            request.body = try encode(body)
            return request
        }
    }

    #if !os(WASI)
    public static func buildClassifier(
        credential: VoiceCredential,
        model: String,
        instructions: String,
        message: String,
        maxTokens: Int? = nil,
        temperature: Double? = nil,
        purpose: String? = nil
    ) throws -> URLRequest {
        try buildClassifierRequest(credential: credential, model: model, instructions: instructions,
                                   message: message, maxTokens: maxTokens, temperature: temperature,
                                   purpose: purpose).urlRequest
    }
    #endif
}
