import Foundation

/// One stream line as one short readable sentence for the live feed, or `nil` for bookkeeping.
public enum LookupActivity {

    /// One glanceable pane line.
    private static let maxLength = 80

    /// A delegation description is already a summary, so it is cut shorter than a command.
    private static let maxDelegationLength = 60

    /// CLI wordings for a permission refusal: the only `tool_result` that is not noise.
    private static let denialMarkers = ["claude requested permissions to", "permission was denied"]

    /// Shared with the pane that colours it; two copies would silently drop the warning colour.
    public static let blockedPrefix = "Blocked: "

    public static func isBlocked(_ line: String) -> Bool { line.hasPrefix(blockedPrefix) }

    /// One line is a heartbeat, not a narrative; five fit under a brief without shoving the pane around.
    public static let inlineLineLimit = 5

    /// Whether a feed's disclosure is open: open while live, closed when finished; the person's choice wins.
    public struct FeedExpansion: Equatable, Sendable {
        public private(set) var isOpen: Bool
        private var decidedByPerson = false

        public init(live: Bool) { isOpen = live }

        public mutating func personSet(_ open: Bool) {
            decidedByPerson = true
            isOpen = open
        }

        public mutating func liveChanged(to live: Bool) {
            guard !decidedByPerson else { return }
            isOpen = live
        }
    }

    // MARK: - Claude

    /// One line of `claude -p --output-format stream-json --verbose`. `nil` for noise and the `result` line.
    public static func describe(claudeLine: String) -> String? {
        guard let event = object(from: claudeLine) else { return nil }
        // `user` carries tool results; only a refusal is shown. `system`, `rate_limit_event`, `result` are bookkeeping.
        if event["type"] as? String == "user" { return denial(in: event) }
        guard event["type"] as? String == "assistant",
              let message = event["message"] as? [String: Any],
              let content = message["content"] as? [[String: Any]] else { return nil }

        // First describable block wins, so `thinking` then `tool_use` reads as the tool call.
        for block in content {
            switch block["type"] as? String {
            case "tool_use":
                guard let name = block["name"] as? String else { continue }
                return clamp(phrase(tool: name, input: block["input"] as? [String: Any] ?? [:]))
            case "text":
                guard let text = (block["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !text.isEmpty else { continue }
                // Plan-field blocks are never shown raw: "Writing: claims", and the prose around them is dropped.
                let (prose, fields) = PlanFieldBlocks.stripped(text)
                if !fields.isEmpty || text.contains(PlanFieldBlocks.open) {
                    return clamp(PlanFieldBlocks.status(fields))
                }
                if prose.isEmpty || PlanFieldBlocks.looksLikeJSON(prose) { continue }
                return "Thinking: " + clamp(firstSentence(of: prose))
            default:
                continue
            }
        }
        return nil
    }

    /// `mcp__<server>__<tool>`. Also read by `WorkingDocumentBuilder`.
    public static let mcpPrefix = "mcp__"

    /// Input keys an MCP call is most likely about, best first. No general rule exists; these fit the servers in use.
    private static let mcpArgumentKeys = ["id", "query", "symbol", "path", "url"]

    /// Fits an id, slug or short query, not a pasted paragraph.
    private static let maxMCPArgumentLength = 40

    /// The file, pattern or host, never the whole input. Shared with `WorkingDocumentBuilder`.
    public static func phrase(tool name: String, input: [String: Any]) -> String {
        if name.hasPrefix(mcpPrefix), let phrase = mcpPhrase(tool: name, input: input) { return phrase }
        switch name {
        case "Read":
            guard let path = input["file_path"] as? String, !path.isEmpty else { return "Reading a file" }
            return "Reading \((path as NSString).lastPathComponent)"
        case "Bash":
            // The command carries the information; "Using Bash" carries none.
            guard let command = input["command"] as? String else { return "Running a command" }
            return "Running: \(shortCommand(command))"
        case "Write":
            guard let path = input["file_path"] as? String, !path.isEmpty else { return "Writing a file" }
            return "Writing \((path as NSString).lastPathComponent)"
        case "Edit", "MultiEdit":
            guard let path = input["file_path"] as? String, !path.isEmpty else { return "Editing a file" }
            return "Editing \((path as NSString).lastPathComponent)"
        case "NotebookEdit":
            guard let path = input["notebook_path"] as? String, !path.isEmpty else { return "Editing a notebook" }
            return "Editing \((path as NSString).lastPathComponent)"
        case "Task", "Agent":
            // A subagent can spend minutes alone, so what it was asked is the useful fact.
            guard let description = (input["description"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !description.isEmpty
            else { return "Delegating to a subagent" }
            return "Delegating: \(clamp(description, to: maxDelegationLength))"
        case "Grep":
            guard let pattern = input["pattern"] as? String else { return "Searching the code" }
            return "Searching for '\(pattern)'"
        case "Glob":
            guard let pattern = input["pattern"] as? String else { return "Listing files" }
            return "Listing \(pattern)"
        case "WebFetch":
            guard let url = input["url"] as? String, let host = URL(string: url)?.host else { return "Fetching a page" }
            return "Fetching \(host)"
        case "WebSearch":
            guard let query = input["query"] as? String else { return "Searching the web" }
            return "Searching the web for '\(query)'"
        default:
            return "Using \(name)"
        }
    }

    /// "Linear: get project X": who, what, about what. Never the raw wire name.
    /// `nil` for `mcp__` with nothing behind it, so the caller falls back to "Using <name>".
    private static func mcpPhrase(tool name: String, input: [String: Any]) -> String? {
        let parts = name.dropFirst(mcpPrefix.count).components(separatedBy: "__")
        guard parts.count >= 2 else { return nil }
        guard let server = parts[0].split(separator: "_").last.map(String.init), !server.isEmpty
        else { return nil }
        let tool = parts[1...].joined(separator: " ")
            .replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: .whitespaces)
        guard !tool.isEmpty else { return nil }

        guard let argument = mcpArgument(input) else { return "\(server): \(tool)" }
        return "\(server): \(tool) \(argument)"
    }

    /// First non-empty key from `mcpArgumentKeys`, clipped. Numeric ids are read too (Linear returns both shapes).
    private static func mcpArgument(_ input: [String: Any]) -> String? {
        for key in mcpArgumentKeys {
            guard let value = input[key] else { continue }
            let text: String
            if let string = value as? String {
                text = string
            } else if let number = value as? NSNumber {
                text = number.stringValue
            } else {
                continue
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\n", with: " ")
            guard !trimmed.isEmpty else { continue }
            return String(trimmed.prefix(maxMCPArgumentLength))
        }
        return nil
    }

    // MARK: - Cursor

    public static func describe(cursorLine: String) -> String? {
        guard let event = object(from: cursorLine),
              let type = event["type"] as? String else { return nil }
        guard type != "result" else { return nil }

        if type == "tool_call", event["subtype"] as? String == "started",
           let toolCall = event["tool_call"] as? [String: Any] {
            if let write = toolCall["writeToolCall"] as? [String: Any],
               let args = write["args"] as? [String: Any],
               let path = args["path"] as? String, !path.isEmpty {
                return clamp("Writing \((path as NSString).lastPathComponent)")
            }
            if let read = toolCall["readToolCall"] as? [String: Any],
               let args = read["args"] as? [String: Any],
               let path = args["path"] as? String, !path.isEmpty {
                return clamp("Reading \((path as NSString).lastPathComponent)")
            }
            return "Using a tool"
        }
        return nil
    }

    // MARK: - Codex

    /// One line of `codex exec --json`: commands started and failed. Success says nothing.
    public static func describe(codexLine: String) -> String? {
        guard let event = object(from: codexLine),
              let kind = event["type"] as? String,
              kind == "item.started" || kind == "item.completed",
              let item = event["item"] as? [String: Any] else { return nil }

        switch item["type"] as? String {
        case "command_execution":
            guard let command = item["command"] as? String else { return nil }
            let stripped = clamp(shellCommand(from: command))
            switch (kind, item["status"] as? String) {
            case ("item.started", _): return "Running: \(stripped)"
            case ("item.completed", "failed"): return "Command failed: \(stripped)"
            default: return nil
            }
        case "file_change":
            // `in_progress` and `completed` describe one edit; report it once.
            guard kind == "item.completed" else { return nil }
            return fileChange(in: item)
        default:
            return nil
        }
    }

    /// A Codex work run writes files through `apply_patch`, so without this a working board narrates silence.
    private static func fileChange(in item: [String: Any]) -> String? {
        guard let changes = item["changes"] as? [[String: Any]],
              let first = changes.first,
              let path = first["path"] as? String, !path.isEmpty else { return nil }

        let verb: String
        switch first["kind"] as? String {
        case "add": verb = "Wrote"
        case "delete": verb = "Deleted"
        default: verb = "Edited"
        }
        let name = (path as NSString).lastPathComponent
        // Name the first file and count the rest.
        guard changes.count > 1 else { return clamp("\(verb) \(name)") }
        let rest = changes.count - 1
        return clamp("\(verb) \(name) and \(rest) more file\(rest == 1 ? "" : "s")")
    }

    /// Strips the `/bin/bash -lc '…'` wrapper and its quoting (both `'` and `"` occur).
    private static func shellCommand(from command: String) -> String {
        var body = command
        for prefix in ["/bin/bash -lc ", "/bin/sh -lc ", "/bin/bash -c ", "/bin/sh -c "] where body.hasPrefix(prefix) {
            body = String(body.dropFirst(prefix.count))
            break
        }
        body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        for quote in ["'", "\""] where body.count >= 2 && body.hasPrefix(quote) && body.hasSuffix(quote) {
            body = String(body.dropFirst().dropLast())
            break
        }
        // A multi-line heredoc would break the pane's one line.
        return body.replacingOccurrences(of: "\n", with: " ")
    }

    // MARK: - Shared

    private static func object(from line: String) -> [String: Any]? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func firstSentence(of text: String) -> String {
        let flattened = text.replacingOccurrences(of: "\n", with: " ")
        for (offset, character) in flattened.enumerated() where ".!?".contains(character) {
            let index = flattened.index(flattened.startIndex, offsetBy: offset)
            let next = flattened.index(after: index)
            // A period in `README.md` or `1.5` is not a terminator; only count it at a word boundary.
            if next == flattened.endIndex || flattened[next] == " " {
                return String(flattened[...index])
            }
        }
        return flattened
    }

    private static func clamp(_ text: String, to limit: Int = maxLength) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit - 1)) + "…"
    }

    /// A multi-line command becomes its first line, and a leading `cd … && ` comes off unless nothing would remain.
    private static func shortCommand(_ command: String) -> String {
        let firstLine = command
            .split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            .first.map(String.init) ?? command
        var body = firstLine.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.hasPrefix("cd "), let separator = body.range(of: " && ") {
            let rest = String(body[separator.upperBound...]).trimmingCharacters(in: .whitespaces)
            if !rest.isEmpty { body = rest }
        }
        return body
    }

    /// `Blocked: …` for a permission refusal, else `nil`. Content may be a string or a list of text blocks.
    private static func denial(in event: [String: Any]) -> String? {
        guard let message = event["message"] as? [String: Any],
              let content = message["content"] as? [[String: Any]] else { return nil }
        for block in content where block["type"] as? String == "tool_result" {
            let text: String
            if let plain = block["content"] as? String {
                text = plain
            } else if let blocks = block["content"] as? [[String: Any]] {
                text = blocks.compactMap { $0["text"] as? String }.joined(separator: " ")
            } else {
                continue
            }
            let flattened = text.replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let lowered = flattened.lowercased()
            guard denialMarkers.contains(where: { lowered.contains($0) }) else { continue }
            return blockedPrefix + clamp(flattened)
        }
        return nil
    }
}
