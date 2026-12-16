import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard

extension VoiceRequest {

    /// Whether the model decides about tools or must call one. Each wire spells it differently, and a wrong spelling is silently ignored.
    public enum ToolChoice: Sendable, Equatable {
        /// Nothing is written to the body.
        case auto
        /// Some tool must be called; the model still picks which, since it wrote the promise the guard caught.
        case required
    }

    /// Chosen for latency, not capability: Haiku's time-to-first-audio and tail beat Sonnet's.
    public static let defaultModel = ModelCatalog.Role.voiceClaude

    /// The model's ceiling, not a product cap: a lower cap truncated `draw` calls mid-`tool_use`. 8192 is valid for every current Claude model.
    public static let anthropicMaxTokens = 8192

    /// Thinking shares this ceiling and Sonnet 5 thinks by default; at a lower cap it spent the whole budget and wrote no document.
    public static let authoringMaxTokens = 64000

    // `chatCompletionsVoiceMaxTokens` (4096) is in Runtime, beside the classifier builder that reads it.

    /// Reasoning shares `max_completion_tokens` on this wire, so it is set; it matches `authoringMaxTokens` so the two do not drift.
    public static let chatCompletionsAuthoringMaxTokens = authoringMaxTokens
    /// Cerebras's `max_tokens`, separate from OpenAI's 4k `max_completion_tokens` voice ceiling.
    public static let cerebrasVoiceMaxTokens = 32768

    /// Single-turn sugar over the `messages:` overload. `streaming` asks for an SSE stream.
    public static func build(
        credential: VoiceCredential,
        context: VoiceContext.Assembled,
        utterance: String,
        model: String = defaultModel,
        streaming: Bool = false,
        toolChoice: ToolChoice = .auto,
        tools: [VoiceTool] = VoiceTool.all
    ) throws -> HTTPRequest {
        try build(
            credential: credential,
            context: context,
            messages: [ConversationMessage(role: .user, text: utterance)],
            model: model,
            streaming: streaming,
            toolChoice: toolChoice,
            tools: tools
        )
    }

    /// `messages` is `ConversationHistory.messages`: every prior turn plus the one that triggered this request.
    public static func build(
        credential: VoiceCredential,
        context: VoiceContext.Assembled,
        messages: [ConversationMessage],
        model: String = defaultModel,
        streaming: Bool = false,
        toolChoice: ToolChoice = .auto,
        tools: [VoiceTool] = VoiceTool.all
    ) throws -> HTTPRequest {
        let messages = requestMessages(messages)
        switch credential.wireFormat {
        case .anthropicMessages: return try anthropic(credential, context, messages, model, streaming, toolChoice, tools)
        case .openAIResponses: return try openAI(credential, context, messages, model, streaming, toolChoice, tools)
        case .chatGPTResponses: return try chatGPT(credential, context, messages, model, streaming, toolChoice, tools)
        case .openAIChatCompletions:
            return try chatCompletions(credential, context, messages, model, streaming, toolChoice, tools)
        }
    }

    /// Makes the history well-formed for the wire: drops empty assistant messages and repeats, joins adjacent user turns, folds `context` notes into a user turn. Returns the original if the rules would empty it (empty is a 400).
    static func requestMessages(_ messages: [ConversationMessage]) -> [ConversationMessage] {
        var clean: [ConversationMessage] = []
        var notes: [String] = []

        func appendUser(_ text: String, turns: [UUID]) {
            if let last = clean.last, last.role == .user {
                clean[clean.count - 1] = ConversationMessage(
                    role: .user, text: joinedUserTurns(last.text, text), turns: last.turns + turns)
            } else {
                clean.append(ConversationMessage(role: .user, text: text, turns: turns))
            }
        }

        /// Notes waiting for a user turn, placed behind the latest one (or
        /// as a turn of their own) because something else comes next.
        func flushNotesBehind() {
            guard !notes.isEmpty else { return }
            let block = CanvasLines.noteBlock(notes)
            notes.removeAll()
            if let last = clean.last, last.role == .user {
                clean[clean.count - 1] = ConversationMessage(
                    role: .user, text: last.text + "\n\n" + block, turns: last.turns)
            } else {
                clean.append(ConversationMessage(role: .user, text: block))
            }
        }

        for message in messages {
            let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            switch message.role {
            case .context:
                notes.append(CanvasLines.contextNote(text))
            case .assistant:
                flushNotesBehind()
                // The model reads a repeated line as a habit of its own.
                if let last = clean.last, last.role == .assistant, last.text == message.text { continue }
                clean.append(message)
            case .user:
                if notes.isEmpty {
                    appendUser(message.text, turns: message.turns)
                } else {
                    let block = CanvasLines.noteBlock(notes)
                    notes.removeAll()
                    appendUser(block + "\n\n" + message.text, turns: message.turns)
                }
            }
        }
        flushNotesBehind()
        return clean.isEmpty ? messages.filter { $0.role != .context } : clean
    }

    /// When the later turn already begins with the earlier one (a repeated recogniser final), the later text alone is the sentence.
    static func joinedUserTurns(_ first: String, _ second: String) -> String {
        let earlier = first.trimmingCharacters(in: .whitespacesAndNewlines)
        let later = second.trimmingCharacters(in: .whitespacesAndNewlines)
        if earlier.isEmpty { return later }
        if later.isEmpty { return earlier }
        if later.lowercased().hasPrefix(earlier.lowercased()) { return later }
        return earlier + " " + later
    }

    /// Turns thinking off on authoring for Claude models that accept it: Sonnet 5.5 takes `between_tools` (`disabled` is a 400); Opus 5.5, Fable and unknown models get nothing.
    static func thinkingOffField(model: String) -> [String: String]? {
        let id = model.lowercased()
        if id.hasPrefix("claude-sonnet-5-5") { return ["type": "between_tools"] }
        let disables = ["claude-sonnet-5", "claude-opus-5", "claude-opus-4-8", "claude-opus-4-7",
                        "claude-opus-4-6", "claude-sonnet-4-6", "claude-haiku-5-5"]
        if disables.contains(where: { id == $0 || id.hasPrefix($0 + "-") || id.hasPrefix($0 + "[") }),
           !id.hasPrefix("claude-opus-5-5") {
            return ["type": "disabled"]
        }
        return nil
    }

    public static func buildPlain(
        credential: VoiceCredential,
        system: String,
        messages: [ConversationMessage],
        model: String,
        streaming: Bool,
        thinkingOff: Bool = false,
        reasoningEffort: String? = nil,
        purpose: String? = nil,
        images: [VoiceImage] = []
    ) throws -> HTTPRequest {
        // A structured call may name its effort: `reasoning.effort` on Responses, thinking off on Anthropic; chat completions keeps the person's setting.
        let thinkingOff = thinkingOff || reasoningEffort != nil
        // A `context` note has no role on any wire.
        let messages = messages.contains { $0.role == .context } ? requestMessages(messages) : messages
        // Images ride the last user message, as on a voice turn.
        var wire = messages.map { WireMessage(role: $0.role, parts: [.text($0.text)]) }
        if !images.isEmpty, let last = wire.lastIndex(where: { $0.role == .user }) {
            wire[last].parts = images.map(WirePart.image) + wire[last].parts
        }
        switch credential.wireFormat {
        case .anthropicMessages:
            var request = try anthropicSkeleton(credential)
            var body = baseBody(.anthropicMessages, model: model)
            body["max_tokens"] = authoringMaxTokens
            body["system"] = plainSystemBlocks(system, identity: credential.kind == .claudeOAuth)
            body["messages"] = anthropicMessages(wire)
            if streaming { body["stream"] = true }
            if thinkingOff, let thinking = thinkingOffField(model: model) { body["thinking"] = thinking }
            request.body = try encode(body)
            return request

        case .openAIResponses:
            var request = try openAISkeleton(credential)
            var body = baseBody(.openAIResponses, model: model)
            body["instructions"] = system
            body["input"] = responsesInput(wire)
            if let reasoningEffort { body["reasoning"] = ["effort": reasoningEffort] }
            if streaming { body["stream"] = true }
            request.body = try encode(body)
            return request

        case .chatGPTResponses:
            var request = try chatGPTSkeleton()
            var body = baseBody(.chatGPTResponses, model: model)
            body["instructions"] = system
            body["input"] = chatGPTWireInput(wire)
            if let reasoningEffort { body["reasoning"] = ["effort": reasoningEffort] }
            if streaming { body["stream"] = true }
            request.body = try encode(body)
            return request

        case .openAIChatCompletions:
            // The system prompt is the first message; chat completions has no cache marking, so the prompt is re-read every call.
            var request = try chatCompletionsSkeleton(credential)
            // On Bicycle Cloud with the per-purpose switch, the island author asks for the island slot; whiteboard drawing keeps `saral-author`.
            let slot = BicycleCloudModels.slot(credential: credential, model: model,
                                               purpose: purpose ?? ModelTrace.purpose ?? BicycleCloudModels.Purpose.author)
            var body = baseBody(.openAIChatCompletions, model: slot?.model ?? model)
            let systemMessage: [[String: Any]] = [["role": "system", "content": system]]
            body["messages"] = systemMessage + chatCompletionsMessages(wire)
            if let id = PromptSource.serverID(for: system, url: request.url) { body["prompt_id"] = id.rawValue }
            body.merge(chatCompletionLimit(credential, standard: chatCompletionsAuthoringMaxTokens,
                                           cerebras: cerebrasVoiceMaxTokens)) { _, replacement in replacement }
            // Top-level on this wire. Omitted on `.endpointDefault`: an unknown endpoint may refuse it rather than ignore it.
            if let slot {
                if let effort = slot.effort { body["reasoning_effort"] = effort.rawValue }
            } else if let effort = credential.effort.wireValue { body["reasoning_effort"] = effort }
            if streaming { body["stream"] = true }
            request.body = try encode(body)
            return request
        }
    }

    public static let memoryManagerDefaultModel = ModelCatalog.Role.memoryManagerClaude

    private static func anthropic(
        _ credential: VoiceCredential, _ context: VoiceContext.Assembled,
        _ messages: [ConversationMessage], _ model: String, _ streaming: Bool,
        _ toolChoice: ToolChoice, _ tools: [VoiceTool]
    ) throws -> HTTPRequest {
        var request = try anthropicSkeleton(credential)

        var body = baseBody(.anthropicMessages, model: model)
        body["max_tokens"] = anthropicMaxTokens
        let system = systemBlocks(context, identity: credential.kind == .claudeOAuth)
        if !system.isEmpty { body["system"] = system }
        body["messages"] = anthropicMessages(voiceMessages(messages, context))
        if !tools.isEmpty { body["tools"] = tools.map(\.anthropicJSON) }
        // Anthropic spells "some tool, you pick" as an object.
        if toolChoice == .required, !tools.isEmpty { body["tool_choice"] = ["type": "any"] }
        if streaming { body["stream"] = true }
        request.body = try encode(body)
        return request
    }

    /// Only the stable prompt, marked `ephemeral` so the provider caches it; the live part opens the newest user message.
    private static func systemBlocks(_ context: VoiceContext.Assembled, identity: Bool) -> [[String: Any]] {
        let stable = stablePrompt(context)
        var blocks: [[String: Any]] = []
        // Not the cache breakpoint: marking the block after it caches identity and metadata together.
        if identity {
            blocks.append(["type": "text", "text": claudeCodeIdentity])
        }
        // An empty block would carry a cache marker on nothing; it may be rejected.
        if !stable.isEmpty {
            blocks.append(["type": "text", "text": stable, "cache_control": ["type": "ephemeral"]])
        }
        return blocks
    }

    static func stablePrompt(_ context: VoiceContext.Assembled) -> String {
        String(context.prompt.prefix(max(0, min(context.cacheablePrefixLength, context.prompt.count))))
    }

    static func livePrompt(_ context: VoiceContext.Assembled) -> String {
        String(context.prompt.dropFirst(max(0, min(context.cacheablePrefixLength, context.prompt.count))))
    }

    enum WirePart {
        case text(String)
        /// Sent after its caption.
        case image(VoiceImage)
    }

    /// A message as any wire sends it; `cacheEnd` closes the cached prefix.
    struct WireMessage {
        let role: ConversationMessage.Role
        var parts: [WirePart]
        var cacheEnd = false
    }

    /// Stable system, then the history with each turn's attachments on its own message (cached), then the newest
    /// user message opening with the live context.
    static func voiceMessages(_ messages: [ConversationMessage], _ context: VoiceContext.Assembled) -> [WireMessage] {
        let newest = messages.lastIndex { $0.role == .user }
        let live = livePrompt(context)
        var wire = messages.indices.map { index -> WireMessage in
            let message = messages[index]
            guard message.role == .user else { return WireMessage(role: message.role, parts: [.text(message.text)]) }
            let isNewest = index == newest
            // The newest turn's own capture comes from `context`, which may be read before its record is written.
            var earlier: [TurnAttachment] = []
            for attachment in message.turns.flatMap(TurnRecords.attachments(for:))
                where !earlier.contains(attachment) && !(isNewest && context.attachments.contains(attachment)) {
                earlier.append(attachment)
            }
            let lines = earlier.flatMap(\.voiceParts).filter { $0.image == nil }.map(\.line).joined(separator: "\n")
            let images = (context.seesImages ? VoiceImage.images(of: earlier) : []) + (isNewest ? context.images : [])
            return WireMessage(role: .user, parts: [isNewest ? live : "", lines].filter { !$0.isEmpty }.map(WirePart.text)
                + images.map(WirePart.image) + [.text(message.text)])
        }
        if newest == nil, !live.isEmpty { wire.append(WireMessage(role: .user, parts: [.text(live)])) }
        if let newest, newest > 0 { wire[newest - 1].cacheEnd = true }
        return wire
    }

    /// Text alone goes as one string; with an image, each part goes as its own block in the wire's shapes.
    static func content(_ message: WireMessage, text: String, image: (VoiceImage) -> [String: Any]) -> Any {
        let texts = message.parts.compactMap { part -> String? in
            if case let .text(line) = part { return line }
            return nil
        }
        guard texts.count < message.parts.count else { return texts.joined(separator: "\n\n") }
        return message.parts.flatMap { part -> [[String: Any]] in
            switch part {
            case let .text(line): [["type": text, "text": line]]
            case let .image(picture): [["type": text, "text": picture.caption], image(picture)]
            }
        }
    }

    static func anthropicMessages(_ wire: [WireMessage]) -> [[String: Any]] {
        wire.map { message -> [String: Any] in
            let rendered = content(message, text: "text") { image in
                ["type": "image", "source": ["type": "base64", "media_type": image.mediaType, "data": image.base64]]
            }
            guard message.cacheEnd else { return ["role": message.role.rawValue, "content": rendered] }
            var blocks = rendered as? [[String: Any]] ?? [["type": "text", "text": rendered]]
            blocks[blocks.count - 1]["cache_control"] = ["type": "ephemeral"]
            return ["role": message.role.rawValue, "content": blocks]
        }
    }

    /// A single user turn goes as a bare string.
    static func responsesInput(_ wire: [WireMessage]) -> Any {
        let messages = wire.map { message -> [String: Any] in
            ["role": message.role.rawValue,
             "content": content(message, text: "input_text") { ["type": "input_image", "image_url": $0.dataURL] }]
        }
        if messages.count == 1, wire[0].role == .user, let only = messages[0]["content"] as? String { return only }
        return messages
    }

    /// Replayed assistant history must be `output_text`.
    static func chatGPTWireInput(_ wire: [WireMessage]) -> [[String: Any]] {
        wire.map { message -> [String: Any] in
            let type = message.role == .assistant ? "output_text" : "input_text"
            let rendered = content(message, text: type) { ["type": "input_image", "image_url": $0.dataURL] }
            return ["role": message.role.rawValue,
                    "content": rendered as? [[String: Any]] ?? [["type": type, "text": rendered]]]
        }
    }

    static func chatCompletionsMessages(_ wire: [WireMessage]) -> [[String: Any]] {
        wire.map { message -> [String: Any] in
            ["role": message.role.rawValue,
             "content": content(message, text: "text") { ["type": "image_url", "image_url": ["url": $0.dataURL]] }]
        }
    }

    private static func openAI(
        _ credential: VoiceCredential, _ context: VoiceContext.Assembled,
        _ messages: [ConversationMessage], _ model: String, _ streaming: Bool,
        _ toolChoice: ToolChoice, _ tools: [VoiceTool]
    ) throws -> HTTPRequest {
        var request = try openAISkeleton(credential)

        // `store: false` comes with the shared defaults: voice turns are stateless. The stable prefix is cached automatically.
        var body = baseBody(.openAIResponses, model: model)
        body["instructions"] = stablePrompt(context)
        body["input"] = responsesInput(voiceMessages(messages, context))
        // OpenAI names the schema `parameters`; Anthropic's shape would be silently ignored.
        if !tools.isEmpty { body["tools"] = tools.map(\.openAIJSON) }
        // No `max_output_tokens`: omitting it means no cap, so a `draw` call is never cut off.

        // Responses spells the same instruction as a bare string.
        if toolChoice == .required, !tools.isEmpty { body["tool_choice"] = "required" }
        if streaming { body["stream"] = true }
        request.body = try encode(body)
        return request
    }

    private static func chatGPT(
        _ credential: VoiceCredential, _ context: VoiceContext.Assembled,
        _ messages: [ConversationMessage], _ model: String, _ streaming: Bool,
        _ toolChoice: ToolChoice, _ tools: [VoiceTool]
    ) throws -> HTTPRequest {
        var request = try chatGPTSkeleton()

        var body = baseBody(.chatGPTResponses, model: model)
        body["instructions"] = stablePrompt(context)
        body["input"] = chatGPTWireInput(voiceMessages(messages, context))
        if !tools.isEmpty { body["tools"] = tools.map(\.openAIJSON) }
        // Luna accepts `none`; voice replies are latency-sensitive.
        if model == ModelCatalog.ID.gpt56Luna {
            body["reasoning"] = ["effort": "none"]
        }
        // Not verified against the live wham backend. If it rejects "required", use `{"type": "function", "name": "<tool>"}`.
        if toolChoice == .required, !tools.isEmpty { body["tool_choice"] = "required" }
        if streaming { body["stream"] = true }
        request.body = try encode(body)
        return request
    }

    /// Chat completions nests tools under `function`; the flat Responses shape is accepted and ignored. Reasoning and reply share one output allowance, so a limit is sent.
    private static func chatCompletions(
        _ credential: VoiceCredential, _ context: VoiceContext.Assembled,
        _ messages: [ConversationMessage], _ model: String, _ streaming: Bool,
        _ toolChoice: ToolChoice, _ tools: [VoiceTool]
    ) throws -> HTTPRequest {
        var request = try chatCompletionsSkeleton(credential)

        // The stable system prompt leads, so the host's automatic prefix cache holds it across turns.
        let chatMessages: [[String: Any]] = [["role": "system", "content": stablePrompt(context)]]
            + chatCompletionsMessages(voiceMessages(messages, context))

        // On Bicycle Cloud with the per-purpose switch, a spoken turn asks for the voice slot and sends no effort.
        let slot = BicycleCloudModels.slot(credential: credential, model: model,
                                           purpose: BicycleCloudModels.Purpose.voice)
        var body = baseBody(.openAIChatCompletions, model: slot?.model ?? model)
        body["messages"] = chatMessages
        // Thinking tokens share this allowance, so a ceiling is sent here.
        body.merge(chatCompletionLimit(credential, standard: chatCompletionsVoiceMaxTokens,
                                       cerebras: cerebrasVoiceMaxTokens)) { _, replacement in replacement }
        if !tools.isEmpty { body["tools"] = tools.map(\.chatCompletionsJSON) }
        if let slot {
            if let effort = slot.effort { body["reasoning_effort"] = effort.rawValue }
        } else if let effort = credential.effort.wireValue { body["reasoning_effort"] = effort }
        // Inception's `realtime` cuts time-to-first-token, on spoken turns only, gated on the route: other hosts may refuse the field.
        if credential.isInception {
            body["realtime"] = true
            // A final usage chunk with prompt-cache counts; only meaningful while streaming.
            if streaming { body["stream_options"] = ["include_usage": true] }
        } else if credential.kind == .bicycleFastMode, streaming {
            // Bicycle Cloud passes the body through unchanged; the voice_turn event reads token counts from the usage chunk.
            body["stream_options"] = ["include_usage": true]
        }
        if toolChoice == .required, !tools.isEmpty { body["tool_choice"] = "required" }
        if streaming { body["stream"] = true }
        request.body = try encode(body)
        return request
    }

}
