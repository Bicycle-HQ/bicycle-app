import Foundation

/// The agent's raw stream. Decoded beside `AgentProtocol.decode`, never instead; `LookupActivity`'s sentences are unaffected.
public struct AgentStreamEvent: Sendable, Equatable, Codable {
    public enum Kind: Sendable, Equatable, Codable {
        case system(subtype: String)
        case thinking(text: String)
        case text(text: String)
        case toolUse(id: String, name: String, inputJSON: String)
        case toolResult(toolUseID: String, text: String, isError: Bool)
        case permission(tool: String)
        case result(isError: Bool, costUSD: Double?, text: String)
        case unknown(type: String)
    }
    public let kind: Kind
    public let at: Date

    /// The agent thought, wrote or used a tool: its session exists on disk.
    public var isAgentWork: Bool {
        switch kind {
        case .thinking, .text, .toolUse, .toolResult, .result: true
        case .system, .permission, .unknown: false
        }
    }
    public static let maxTextLength = 4000
    /// Agent text carries the deep run's plan fields; tool output and thinking stay at `maxTextLength`.
    public static let maxAgentTextLength = 200_000

    /// A field block open in clipped text may have lost its end.
    public static func isClipped(agentText text: String) -> Bool { text.count >= maxAgentTextLength }

    /// The subagent's starting `Agent`/`Task` call id (`parent_tool_use_id`, or `tool_use_id` on `task_*` lines). `nil` is the main agent.
    public var parent: String? = nil
    /// A `task_notification` `status` (`completed`, `failed`, `killed`).
    public var status: String? = nil
    /// Set only from Claude's `system`/`init` line.
    public var model: String? = nil

    public init(kind: Kind, at: Date = Date(), parent: String? = nil, status: String? = nil) {
        self.kind = kind
        self.at = at
        self.parent = parent
        self.status = status
    }

    public static func decode(line: String, at: Date = Date()) -> [AgentStreamEvent] {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"),
              let object = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as? [String: Any],
              let type = object["type"] as? String
        else { return [] }
        switch type {
        case "assistant", "user":
            guard let message = object["message"] as? [String: Any],
                  let content = message["content"] as? [[String: Any]] else { return [] }
            // Only the agent's own words are text; a `user` message is the CLI's side (tool results, injected prompts).
            let isAgent = type == "assistant"
            let parent = (object["parent_tool_use_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return content.compactMap { block -> AgentStreamEvent? in
                switch block["type"] as? String {
                case "thinking":
                    guard isAgent else { return nil }
                    return AgentStreamEvent(kind: .thinking(text: clip(block["thinking"] as? String ?? "")), at: at, parent: parent)
                case "text":
                    guard isAgent else { return nil }
                    let text = withoutEnforcementPrompt(block["text"] as? String ?? "")
                    guard !text.isEmpty else { return nil }
                    return AgentStreamEvent(kind: .text(text: clipAgent(text)), at: at, parent: parent)
                case "tool_use":
                    let input = block["input"] ?? [:]
                    let json = (try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys, .withoutEscapingSlashes]))
                        .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                    return AgentStreamEvent(kind: .toolUse(id: block["id"] as? String ?? "", name: block["name"] as? String ?? "?", inputJSON: clip(json)), at: at, parent: parent)
                case "tool_result":
                    let text: String
                    if let s = block["content"] as? String { text = s }
                    else if let parts = block["content"] as? [[String: Any]] { text = parts.compactMap { $0["text"] as? String }.joined(separator: "\n") }
                    else { text = "" }
                    return AgentStreamEvent(kind: .toolResult(toolUseID: block["tool_use_id"] as? String ?? "", text: clip(text), isError: block["is_error"] as? Bool ?? false), at: at, parent: parent)
                default: return nil
                }
            }
        case "system":
            // A helper's `task_*` line names the call that started it.
            let tool = (object["tool_use_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            var event = AgentStreamEvent(kind: .system(subtype: object["subtype"] as? String ?? ""), at: at,
                                         parent: tool, status: object["status"] as? String)
            if object["subtype"] as? String == "init" {
                event.model = (object["model"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            }
            return [event]
        case "control_request":
            // Same gate as `AgentProtocol.decode`: only `can_use_tool` is a permission ask, not the `initialize` handshake.
            guard let request = object["request"] as? [String: Any],
                  request["subtype"] as? String == "can_use_tool"
            else { return [AgentStreamEvent(kind: .unknown(type: type), at: at)] }
            let tool = request["tool_name"] as? String ?? "?"
            return [AgentStreamEvent(kind: .permission(tool: tool), at: at)]
        case "result":
            // Under `--json-schema` the answer is `structured_output` and `result` is often empty.
            let structured = object["structured_output"] as? [String: Any]
            let plain = (object["result"] as? String) ?? ""
            let text = plain.isEmpty
                ? (structured?["detail"] as? String) ?? (structured?["spoken"] as? String) ?? ""
                : plain
            return [AgentStreamEvent(kind: .result(isError: object["is_error"] as? Bool ?? false, costUSD: object["total_cost_usd"] as? Double, text: clip(text)), at: at)]
        default:
            return [AgentStreamEvent(kind: .unknown(type: type), at: at)]
        }
    }

    /// Maps `codex exec --json` items onto the same raw event contract as Claude.
    public static func decodeCodex(line: String, at: Date = Date()) -> [AgentStreamEvent] {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"),
              let object = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as? [String: Any],
              let kind = object["type"] as? String,
              kind == "item.started" || kind == "item.completed",
              let item = object["item"] as? [String: Any] else { return [] }

        switch item["type"] as? String {
        case "agent_message":
            // A completed message is one block, not a delta; forwarded once so plan-field blocks arrive while the run is open.
            guard kind == "item.completed", let text = item["text"] as? String,
                  !text.isEmpty else { return [] }
            return [AgentStreamEvent(kind: .text(text: clipAgent(text)), at: at)]
        case "command_execution":
            guard let command = item["command"] as? String else { return [] }
            let id = item["id"] as? String ?? ""
            if kind == "item.started" {
                return [AgentStreamEvent(
                    kind: .toolUse(id: id, name: "Bash", inputJSON: inputJSON(["command": command])),
                    at: at
                )]
            }

            let status = item["status"] as? String
            let exitCode = item["exit_code"] as? Int
            return [AgentStreamEvent(
                kind: .toolResult(
                    toolUseID: id,
                    text: clip(item["aggregated_output"] as? String ?? ""),
                    isError: status == "failed" || (exitCode.map { $0 != 0 } ?? false)
                ),
                at: at
            )]
        case "mcp_tool_call":
            return decodeCodexMCP(item, started: kind == "item.started", at: at)
        case "file_change":
            return decodeCodexFileChange(item, completed: kind == "item.completed", at: at)
        default:
            return []
        }
    }

    /// One `Write`/`Edit` call plus result per changed file, only on completion (`item.started` is the same edit).
    private static func decodeCodexFileChange(_ item: [String: Any], completed: Bool, at: Date) -> [AgentStreamEvent] {
        guard completed, let changes = item["changes"] as? [[String: Any]] else { return [] }
        let id = item["id"] as? String ?? ""
        let failed = item["status"] as? String == "failed"
        return changes.enumerated().flatMap { offset, change -> [AgentStreamEvent] in
            guard let path = change["path"] as? String, !path.isEmpty else { return [] }
            let call = id.isEmpty ? "" : "\(id)#\(offset)"
            let name = change["kind"] as? String == "add" ? "Write" : "Edit"
            return [AgentStreamEvent(kind: .toolUse(id: call, name: name, inputJSON: inputJSON(["file_path": path])), at: at),
                    AgentStreamEvent(kind: .toolResult(toolUseID: call, text: "", isError: failed), at: at)]
        }
    }

    /// Named `mcp__<server>__<tool>` like Claude's; a `codex_apps` dotted tool name is split so the app reads as the server.
    private static func decodeCodexMCP(_ item: [String: Any], started: Bool, at: Date) -> [AgentStreamEvent] {
        let id = item["id"] as? String ?? ""
        let server = item["server"] as? String ?? ""
        let rawTool = item["tool"] as? String ?? ""
        guard !rawTool.isEmpty else { return [] }
        var app = server
        var action = rawTool
        if let dot = rawTool.firstIndex(of: ".") {
            app = String(rawTool[..<dot])
            action = String(rawTool[rawTool.index(after: dot)...])
        }
        let name = LookupActivity.mcpPrefix + (app.isEmpty ? "mcp" : app) + "__" + action
        let arguments = item["arguments"] as? [String: Any] ?? [:]
        if started {
            return [AgentStreamEvent(kind: .toolUse(id: id, name: name, inputJSON: inputJSON(arguments)), at: at)]
        }

        let error = (item["error"] as? [String: Any])?["message"] as? String
        let result = item["result"] as? [String: Any]
        let text = (result?["content"] as? [[String: Any]])?
            .compactMap { $0["text"] as? String }.joined(separator: "\n") ?? ""
        let failed = item["status"] as? String == "failed" || error != nil
        return [AgentStreamEvent(
            kind: .toolResult(toolUseID: id, text: clip(error ?? text), isError: failed), at: at
        )]
    }

    public static func load(fixture url: URL) throws -> [AgentStreamEvent] {
        try String(contentsOf: url, encoding: .utf8).split(separator: "\n").flatMap { decode(line: String($0)) }
    }

    private static func clip(_ s: String) -> String { s.count > maxTextLength ? String(s.prefix(maxTextLength)) : s }
    private static func clipAgent(_ s: String) -> String {
        s.count > maxAgentTextLength ? String(s.prefix(maxAgentTextLength)) : s
    }

    private static func inputJSON(_ input: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(
            withJSONObject: input, options: [.sortedKeys, .withoutEscapingSlashes]
        ) else { return "{}" }
        return clip(String(decoding: data, as: UTF8.self))
    }

    /// Strips the CLI's structured-output enforcement sentence from the end of an agent block.
    static func withoutEnforcementPrompt(_ text: String) -> String {
        guard let regex = enforcementRegex else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let stripped = regex.stringByReplacingMatches(in: text, range: range, withTemplate: "")
        return stripped.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let enforcementRegex = try? NSRegularExpression(
        pattern: #"\s*(?:\[structured-output-enforce\]|You MUST call the StructuredOutput tool\b).*$"#,
        options: [.dotMatchesLineSeparators]
    )
}
