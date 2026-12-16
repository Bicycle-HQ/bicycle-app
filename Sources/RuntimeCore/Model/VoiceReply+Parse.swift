import Foundation
import Base

extension VoiceReply {
    public static func parse(_ data: Data, wireFormat: VoiceCredential.WireFormat) throws -> VoiceReply {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ParseError.unrecognisedShape
        }

        // An error body first, so the provider's own message reaches the user.
        if let error = root["error"] as? [String: Any],
           let message = error["message"] as? String {
            throw ParseError.provider(message: message)
        }

        switch wireFormat {
        case .anthropicMessages: return try parseAnthropic(root)
        case .openAIResponses, .chatGPTResponses: return try parseOpenAI(root)
        case .openAIChatCompletions: return try parseChatCompletions(root)
        }
    }

    /// Tool calls sit beside the text, not instead of it.
    private static func parseChatCompletions(_ root: [String: Any]) throws -> VoiceReply {
        guard let choice = (root["choices"] as? [[String: Any]])?.first,
              let message = choice["message"] as? [String: Any]
        else { throw ParseError.unrecognisedShape }

        let text = (message["content"] as? String) ?? ""
        var dispatch: Dispatch?
        var refusal: String?

        // Only `send_to_session` becomes a `Dispatch`; `draw` is acted on by the streaming path.
        for call in (message["tool_calls"] as? [[String: Any]]) ?? [] {
            guard let function = call["function"] as? [String: Any],
                  function["name"] as? String == VoiceTool.sendToSession.name
            else { continue }

            // Arguments arrive as a JSON string here, not an object.
            let arguments = argumentObject(function["arguments"] as? String)
            let fields = argumentFields(arguments)
            let brief = fields["brief"] ?? ""
            if brief.isEmpty {
                refusal = emptyBriefRefusal
            } else {
                dispatch = Dispatch(brief: brief, understood: fields["understood"] ?? "")
            }
            break
        }

        // A tool-only response is well-formed.
        guard !text.isEmpty || dispatch != nil || refusal != nil else {
            throw ParseError.unrecognisedShape
        }
        return VoiceReply(text: text, dispatch: dispatch, refusalReason: refusal)
    }

    private static func parseAnthropic(_ root: [String: Any]) throws -> VoiceReply {
        guard let content = root["content"] as? [[String: Any]] else {
            throw ParseError.unrecognisedShape
        }

        var spoken: [String] = []
        var dispatch: Dispatch?
        var refusal: String?

        for block in content {
            switch block["type"] as? String {
            case "text":
                if let text = block["text"] as? String, !text.isEmpty { spoken.append(text) }
            case "tool_use":
                guard block["name"] as? String == VoiceTool.sendToSession.name else { continue }
                let input = block["input"] as? [String: Any]
                let brief = (input?["brief"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                // An empty brief must never become an empty turn injected into a watched session.
                if brief.isEmpty {
                    refusal = emptyBriefRefusal
                } else {
                    let understood = (input?["understood"] as? String)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    dispatch = Dispatch(brief: brief, understood: understood)
                }
            default:
                continue
            }
        }

        // Joined with a space so spoken words do not fuse across blocks.
        return VoiceReply(text: spoken.joined(separator: " "), dispatch: dispatch, refusalReason: refusal)
    }

    private static func parseOpenAI(_ root: [String: Any]) throws -> VoiceReply {
        guard let output = root["output"] as? [[String: Any]] else {
            throw ParseError.unrecognisedShape
        }

        var spoken: [String] = []
        var dispatch: Dispatch?
        var refusal: String?

        for item in output {
            // A Responses tool call is a top-level `output` item with string arguments, not a `content` block.
            if item["type"] as? String == "function_call" {
                guard item["name"] as? String == VoiceTool.sendToSession.name else { continue }
                let arguments = argumentObject(item["arguments"] as? String)
                let fields = argumentFields(arguments)
                let brief = fields["brief"] ?? ""
                // An empty brief must never become an empty turn injected into a watched session.
                if brief.isEmpty {
                    refusal = emptyBriefRefusal
                } else {
                    dispatch = Dispatch(brief: brief, understood: fields["understood"] ?? "")
                }
                continue
            }

            guard let content = item["content"] as? [[String: Any]] else { continue }
            for block in content where block["type"] as? String == "output_text" {
                if let text = block["text"] as? String, !text.isEmpty { spoken.append(text) }
            }
        }

        // A tool-only response is well-formed.
        guard !spoken.isEmpty || dispatch != nil || refusal != nil else {
            throw ParseError.unrecognisedShape
        }
        return VoiceReply(text: spoken.joined(separator: " "), dispatch: dispatch, refusalReason: refusal)
    }

    /// A malformed string yields no fields, so `brief` reads empty and the caller refuses rather than dispatching blind.
    private static func argumentObject(_ arguments: String?) -> [String: Any] {
        guard let arguments,
              let data = arguments.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let fields = object as? [String: Any]
        else { return [:] }
        return fields
    }

    private static func argumentFields(_ arguments: [String: Any]) -> [String: String] {
        arguments.reduce(into: [:]) { out, pair in
            if let text = pair.value as? String {
                out[pair.key] = text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
    }
}
