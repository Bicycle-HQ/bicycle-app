import Base
import Foundation

// Tool output and reasoning are dropped; keys, tokens and email addresses are redacted.

struct ChatDigest: Sendable, Equatable {
    let agent: HarnessID
    let sessionID: String
    let cwd: String
    let startedAt: Date
    let personMessages: [String]
    /// "" when the turn had none.
    let replies: [String]
    /// "typed", "screenshot" or "link".
    var inputs: [String] = []
    let files: [String]
    let toolCounts: [String: Int]
    let patchCount: Int
    let text: String

    var personTurnCount: Int { personMessages.count }

    /// A turn of tool calls only has no reply to replay.
    var repliedTurns: Set<Int> {
        Set(replies.indices.filter { !replies[$0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { $0 + 1 })
    }

    var title: String {
        let first = personMessages.first?.replacingOccurrences(of: "\n", with: " ") ?? ""
        return first.count > 80 ? String(first.prefix(79)) + "…" : first
    }
}

enum ChatDigests {
    static let wanted = 8
    /// Headless runs are not counted: Bicycle's own `codex exec` and `claude -p` runs crowded out every real chat.
    static let scanned = 40
    /// Bounds the peek so a folder full of headless runs still ends.
    static let peeked = 300
    static let minimumPersonTurns = 6
    static let minimumRepliedTurns = 2
    /// About 6,000 tokens. Longer digests keep their start and end.
    static let maxCharacters = 24_000
    /// A recently changed file is treated as still open and skipped.
    static let openWindow: TimeInterval = 10 * 60

    static func modifiedDate(_ url: URL) -> Date? {
        try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    static let maxRedactedShare = 0.2

    /// Off the main actor; big files are read line by line.
    static func collect(agent: HarnessID, home: URL = FileManager.default.homeDirectoryForCurrentUser) async -> [ChatDigest] {
        await Task.detached(priority: .utility) {
            let files = sessionFiles(agent: agent, home: home).prefix(peeked)
            var kept: [ChatDigest] = []
            var read = 0
            var peekedCount = 0
            func skip(_ file: URL, _ reason: String, _ extra: String = "") {
                Trace.line("chat replay digest skipped file=\(file.lastPathComponent) reason=\(reason)\(extra)")
            }
            let now = Date()
            for file in files {
                if kept.count >= wanted || read >= scanned { break }
                peekedCount += 1
                if let changed = modifiedDate(file), now.timeIntervalSince(changed) < openWindow {
                    skip(file, "open", " changed_s_ago=\(Int(now.timeIntervalSince(changed)))")
                    continue
                }
                if let reason = headlessReason(file, agent: agent) {
                    skip(file, reason)
                    continue
                }
                read += 1
                guard let parsed = parse(file, agent: agent) else {
                    skip(file, "empty")
                    continue
                }
                // A resumed or forked Codex session writes more files under one id.
                if kept.contains(where: { $0.sessionID == parsed.digest.sessionID }) {
                    skip(file, "duplicate")
                    continue
                }
                if parsed.digest.personTurnCount < minimumPersonTurns {
                    skip(file, "turns", " turns=\(parsed.digest.personTurnCount)")
                    continue
                }
                if parsed.digest.repliedTurns.count < minimumRepliedTurns {
                    skip(file, "no_replies", " replied=\(parsed.digest.repliedTurns.count)")
                    continue
                }
                if parsed.redactedShare > maxRedactedShare {
                    skip(file, "secrets")
                    continue
                }
                kept.append(parsed.digest)
            }
            Trace.line("chat replay digests agent=\(agent.rawValue) peeked=\(peekedCount) scanned=\(read) kept=\(kept.count)")
            return kept
        }.value
    }

    /// Codex `exec` runs carry source "exec"; Claude `-p`/SDK runs carry entrypoint "sdk-cli"; sub-agent files are agent-*.jsonl.
    static func headlessReason(_ url: URL, agent: HarnessID) -> String? {
        switch agent {
        case .codex:
            guard let first = LineReader(url: url)?.firstLines(1).first,
                  let object = object(first) else { return "empty" }
            guard (object["type"] as? String) == "session_meta" else { return nil }
            let payload = object["payload"] as? [String: Any] ?? [:]
            let source = payload["source"]
            if (source as? String) == "exec" || (payload["originator"] as? String) == "codex_exec" { return "exec" }
            if source != nil, !(source is String) { return "subagent" }
            return nil
        case .claude:
            if url.lastPathComponent.hasPrefix("agent-") { return "subagent" }
            for line in LineReader(url: url)?.firstLines(12) ?? [] {
                guard let object = object(line), let entrypoint = object["entrypoint"] as? String else { continue }
                return entrypoint == "sdk-cli" ? "headless" : nil
            }
            return nil
        default:
            return nil
        }
    }

    // MARK: - Session files

    static func sessionFiles(agent: HarnessID, home: URL) -> [URL] {
        let fm = FileManager.default
        var found: [URL] = []
        switch agent {
        case .codex:
            let root = home.appendingPathComponent(".codex/sessions")
            let walker = fm.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey],
                                       options: [.skipsHiddenFiles])
            while let url = walker?.nextObject() as? URL {
                // Older sessions are zstd-compressed; only plain ones are read.
                if url.pathExtension == "jsonl", url.lastPathComponent.hasPrefix("rollout-") { found.append(url) }
            }
        case .claude:
            let root = home.appendingPathComponent(".claude/projects")
            let projects = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            for project in projects {
                let files = (try? fm.contentsOfDirectory(at: project, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
                found += files.filter { $0.pathExtension == "jsonl" }
            }
        default:
            return []
        }
        func modified(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        }
        return found.map { ($0, modified($0)) }.sorted { $0.1 > $1.1 }.map(\.0)
    }

    // MARK: - Parsing

    private struct Turn {
        var person: String
        var reply = ""
        var image = false
    }

    private struct Builder {
        var sessionID = ""
        var cwd = ""
        var startedAt: Date?
        var turns: [Turn] = []
        var files: [String] = []
        var seenFiles: Set<String> = []
        var toolCounts: [String: Int] = [:]
        var patchCount = 0
        var interactive = true

        mutating func person(_ text: String, image: Bool = false) {
            var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty, image { trimmed = "(a screenshot)" }
            guard !trimmed.isEmpty else { return }
            // Some Codex versions write the same message as an event and an item.
            if let last = turns.last, last.person == trimmed, last.reply.isEmpty {
                if image { turns[turns.count - 1].image = true }
                return
            }
            turns.append(Turn(person: trimmed, image: image || trimmed.contains("[Image #")))
        }

        mutating func reply(_ text: String) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !turns.isEmpty else { return }
            turns[turns.count - 1].reply = trimmed
        }

        mutating func tool(_ name: String) {
            guard !name.isEmpty else { return }
            toolCounts[name, default: 0] += 1
        }

        mutating func file(_ path: String) {
            let trimmed = path.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, seenFiles.insert(trimmed).inserted else { return }
            files.append(trimmed)
        }
    }

    static func parse(_ url: URL, agent: HarnessID) -> (digest: ChatDigest, redactedShare: Double)? {
        var builder = Builder()
        let reader = LineReader(url: url)
        switch agent {
        case .codex: reader?.forEachLine { codexLine($0, into: &builder) }
        case .claude: reader?.forEachLine { claudeLine($0, into: &builder) }
        default: return nil
        }
        guard builder.interactive, !builder.sessionID.isEmpty || !builder.turns.isEmpty else { return nil }
        if builder.sessionID.isEmpty { builder.sessionID = url.deletingPathExtension().lastPathComponent }
        return finish(builder, agent: agent, url: url)
    }

    private static func finish(_ builder: Builder, agent: HarnessID, url: URL) -> (digest: ChatDigest, redactedShare: Double) {
        var redacted = 0
        var total = 0
        func clean(_ text: String) -> String {
            let result = ChatRedaction.redact(text)
            redacted += result.removed
            total += text.count
            return result.text
        }
        let person = builder.turns.map { clean($0.person) }
        let inputs = builder.turns.map { inputKind(person: $0.person, image: $0.image) }
        let replies = builder.turns.map { clean($0.reply) }
        let files = builder.files.map { ChatRedaction.redact($0).text }
        let started = builder.startedAt
            ?? (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
        let text = render(sessionID: builder.sessionID, cwd: builder.cwd, startedAt: started, person: person,
                          replies: replies, files: files, tools: builder.toolCounts, inputs: inputs)
        let digest = ChatDigest(agent: agent, sessionID: builder.sessionID, cwd: builder.cwd, startedAt: started,
                                personMessages: person, replies: replies, inputs: inputs, files: files,
                                toolCounts: builder.toolCounts, patchCount: builder.patchCount, text: text)
        return (digest, total == 0 ? 0 : Double(redacted) / Double(total))
    }

    /// The link wins when both.
    static func inputKind(person: String, image: Bool) -> String {
        if firstLink(in: person) != nil { return "link" }
        return image ? "screenshot" : "typed"
    }

    static func firstLink(in text: String) -> String? {
        guard let range = text.range(of: #"https?://[^\s)>\]"']+"#, options: .regularExpression) else { return nil }
        return String(text[range])
    }

    static func render(sessionID: String, cwd: String, startedAt: Date, person: [String], replies: [String],
                       files: [String], tools: [String: Int], inputs: [String] = [], keep: [Int] = []) -> String {
        let date = ISO8601DateFormatter().string(from: startedAt)
        let toolLine = tools.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .prefix(20).map { "\($0.key) ×\($0.value)" }.joined(separator: ", ")
        let header = [
            "Session: \(sessionID)",
            "Folder: \(cwd.isEmpty ? "unknown" : cwd)",
            "Started: \(date)",
            "Person turns: \(person.count)",
            "Tools: \(toolLine.isEmpty ? "none" : toolLine)",
            "Files touched (\(files.count)): \(files.prefix(40).joined(separator: ", "))",
            "",
        ].joined(separator: "\n")
        var blocks: [String] = []
        for (index, message) in person.enumerated() {
            var lines = ["Turn \(index + 1)", "Person: \(message)"]
            let input = index < inputs.count ? inputs[index] : "typed"
            if input == "link", let link = firstLink(in: message) {
                lines.append("Input: link \(link)")
            } else {
                lines.append("Input: \(input)")
            }
            let reply = index < replies.count ? replies[index] : ""
            let empty = reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            lines.append("Agent: \(empty ? "(no reply text: never take a step from this turn)" : reply)")
            blocks.append(lines.joined(separator: "\n") + "\n")
        }
        let prose = replies.map { proseLength(of: $0) } + Array(repeating: 0, count: max(0, person.count - replies.count))
        return fit(header: header, blocks: blocks, prose: prose, outline: person, limit: maxCharacters, keep: keep)
    }

    static func text(of digest: ChatDigest, keeping turns: [Int]) -> String {
        render(sessionID: digest.sessionID, cwd: digest.cwd, startedAt: digest.startedAt,
               person: digest.personMessages, replies: digest.replies, files: digest.files,
               tools: digest.toolCounts, inputs: digest.inputs, keep: turns.map { $0 - 1 })
    }

    static func compact(_ digest: ChatDigest, number: Int, limit: Int = compactCharacters) -> String {
        let date = ISO8601DateFormatter().string(from: digest.startedAt).prefix(10)
        let header = "Chat \(number). Agent: \(digest.agent.rawValue). Date: \(date). "
            + "Person turns: \(digest.personTurnCount). Changes written: \(digest.patchCount).\n"
        var blocks: [String] = []
        var prose: [Int] = []
        for (index, message) in digest.personMessages.enumerated() {
            let kind = index < digest.inputs.count ? digest.inputs[index] : "typed"
            let reply = index < digest.replies.count ? digest.replies[index] : ""
            let person = cut(collapsedCode(message), to: 500)
            let agent = cut(collapsedCode(reply), to: 1_500)
            // Marked so the picker never takes it.
            let shown = agent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? noReplyMark : agent
            blocks.append("[\(index + 1)] PERSON (\(kind)): \(person)\nAGENT: \(shown)\n")
            prose.append(proseLength(of: reply))
        }
        let replied = digest.repliedTurns
        let outline = digest.personMessages.enumerated().map { index, message in
            replied.contains(index + 1) ? message : "(no reply) " + message
        }
        return fit(header: header, blocks: blocks, prose: prose, outline: outline, limit: limit)
    }

    static let noReplyMark = "(none: no text reply, tool calls only. Never choose this turn.)"

    static let compactCharacters = 5_000

    static func fit(header: String, blocks: [String], prose: [Int], outline: [String], limit: Int,
                    keep: [Int] = []) -> String {
        let total = header.count + blocks.reduce(0) { $0 + $1.count + 1 }
        guard total > limit else { return header + "\n" + blocks.joined(separator: "\n") }
        var shown = Set<Int>()
        var used = header.count
        for turn in keep where blocks.indices.contains(turn) && !shown.contains(turn)
            && used + blocks[turn].count <= header.count + limit / 2 {
            shown.insert(turn)
            used += blocks[turn].count
        }
        var index = 0
        let opening = used + limit / 4
        while index < blocks.count, shown.contains(index) || used + blocks[index].count <= opening {
            if shown.insert(index).inserted { used += blocks[index].count }
            index += 1
        }
        if shown.isEmpty, !blocks.isEmpty {
            shown.insert(0)
            used += min(blocks[0].count, limit / 4)
        }
        let outlineRoom = min(limit / 4, max(0, blocks.count - shown.count) * 92)
        let budget = limit - used - outlineRoom
        var best: (prose: Int, start: Int, end: Int)?
        for start in blocks.indices where !shown.contains(start) {
            var size = 0
            var dense = 0
            for end in start..<blocks.count {
                guard !shown.contains(end), size + blocks[end].count <= budget else { break }
                size += blocks[end].count
                dense += value(prose, end)
                if dense > (best?.prose ?? 0) { best = (dense, start, end) }
            }
        }
        if let best { shown.formUnion(best.start...best.end) }
        var out = [header, "(Long chat: the opening, the densest explanation stretch, and a one-line outline of the "
                   + "other turns.)"]
        var gap: [String] = []
        func flush() {
            guard !gap.isEmpty else { return }
            out.append("[outline] " + gap.joined(separator: "; "))
            gap = []
        }
        for (i, block) in blocks.enumerated() {
            if shown.contains(i) {
                flush()
                out.append(i == 0 && block.count > limit / 4 ? String(block.prefix(limit / 4)) + "…" : block)
            } else {
                let line = (i < outline.count ? outline[i] : "").split(whereSeparator: \.isNewline).joined(separator: " ")
                gap.append("\(i + 1): " + cut(line, to: 80))
            }
        }
        flush()
        return String(out.joined(separator: "\n").prefix(limit + limit / 8))
    }

    private static func value(_ values: [Int], _ i: Int) -> Int { i < values.count ? values[i] : 0 }

    static func proseLength(of text: String) -> Int {
        collapsedCode(text).replacingOccurrences(of: #"\[code block, \d+ lines\]"#, with: "",
                                                 options: .regularExpression).count
    }

    static func collapsedCode(_ text: String) -> String {
        guard text.contains("```") else { return text }
        var out = ""
        var rest = Substring(text)
        while let open = rest.range(of: "```") {
            out += rest[..<open.lowerBound]
            let after = rest[open.upperBound...]
            guard let close = after.range(of: "```") else {
                out += "[code block, \(after.split(separator: "\n").count) lines]"
                return out
            }
            let lines = after[..<close.lowerBound].split(separator: "\n", omittingEmptySubsequences: false).count - 1
            out += "[code block, \(max(1, lines)) lines]"
            rest = after[close.upperBound...]
        }
        return out + rest
    }

    static func cut(_ text: String, to limit: Int) -> String {
        let flat = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return flat.count > limit ? String(flat.prefix(limit - 1)) + "…" : flat
    }

    static func date(_ value: Any?) -> Date? {
        guard let string = value as? String else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: string) ?? ISO8601DateFormatter().date(from: string)
    }

    private static func object(_ line: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
    }

    private static func texts(_ content: Any?, types: Set<String>) -> String {
        if let string = content as? String { return string }
        guard let blocks = content as? [[String: Any]] else { return "" }
        return blocks.compactMap { block -> String? in
            guard let type = block["type"] as? String, types.contains(type) else { return nil }
            return block["text"] as? String
        }.joined(separator: "\n")
    }

    private static func hasImage(_ content: Any?) -> Bool {
        guard let blocks = content as? [[String: Any]] else { return false }
        return blocks.contains { ($0["type"] as? String)?.lowercased().contains("image") == true }
    }

    // MARK: Codex

    /// Older files use `user_message` events instead of `item_completed` UserMessage items.
    private static func codexLine(_ line: Data, into builder: inout Builder) {
        guard line.count < 4_000_000, let object = object(line) else { return }
        let type = object["type"] as? String
        let payload = object["payload"] as? [String: Any] ?? [:]
        if builder.startedAt == nil { builder.startedAt = date(object["timestamp"]) }
        switch type {
        case "session_meta":
            builder.sessionID = payload["id"] as? String ?? payload["session_id"] as? String ?? builder.sessionID
            builder.cwd = payload["cwd"] as? String ?? builder.cwd
            builder.startedAt = date(payload["timestamp"]) ?? builder.startedAt
            if (payload["source"] as? String) == "exec" { builder.interactive = false }
        case "event_msg":
            switch payload["type"] as? String {
            case "item_completed":
                codexItem(payload["item"] as? [String: Any] ?? [:], into: &builder)
            case "user_message":
                if let message = payload["message"] as? String { builder.person(message) }
            case "task_complete":
                if let message = payload["last_agent_message"] as? String { builder.reply(message) }
            case "agent_message":
                if let message = payload["message"] as? String { builder.reply(message) }
            default:
                break
            }
        default:
            break
        }
    }

    private static func codexItem(_ item: [String: Any], into builder: inout Builder) {
        switch item["type"] as? String {
        case "UserMessage":
            builder.person(texts(item["content"], types: ["text", "input_text"]), image: hasImage(item["content"]))
        case "AgentMessage":
            // Commentary is the agent narrating its work, not its answer.
            if (item["phase"] as? String) != "commentary" {
                builder.reply(texts(item["content"], types: ["Text", "text", "output_text"]))
            }
        case "CommandExecution":
            builder.tool("exec_command")
        case "McpToolCall":
            let server = item["server"] as? String ?? "mcp"
            builder.tool("\(server).\(item["tool"] as? String ?? "tool")")
        case "FileChange":
            builder.tool("apply_patch")
            builder.patchCount += 1
            for path in (item["changes"] as? [String: Any] ?? [:]).keys.sorted() { builder.file(path) }
        case "ImageView":
            builder.tool("view_image")
            if let path = item["path"] as? String { builder.file(path) }
        case let other?:
            if other != "Reasoning", other != "ContextCompaction" { builder.tool(other) }
        case nil:
            break
        }
    }

    // MARK: Claude Code

    private static func claudeLine(_ line: Data, into builder: inout Builder) {
        guard line.count < 4_000_000, let object = object(line) else { return }
        let type = object["type"] as? String
        guard type == "user" || type == "assistant" else { return }
        if (object["isSidechain"] as? Bool) == true { return }
        if builder.sessionID.isEmpty, let id = object["sessionId"] as? String { builder.sessionID = id }
        if builder.cwd.isEmpty, let cwd = object["cwd"] as? String { builder.cwd = cwd }
        if builder.startedAt == nil { builder.startedAt = date(object["timestamp"]) }
        let message = object["message"] as? [String: Any] ?? [:]
        let content = message["content"]
        if type == "user" {
            if (object["isMeta"] as? Bool) == true { return }
            if let blocks = content as? [[String: Any]],
               blocks.contains(where: { ($0["type"] as? String) == "tool_result" }) { return }
            let text = texts(content, types: ["text"]).trimmingCharacters(in: .whitespacesAndNewlines)
            // Command echoes, hook output and task notifications start with a tag.
            if text.hasPrefix("<") || text.hasPrefix("[Request interrupted") { return }
            builder.person(text, image: hasImage(content))
            return
        }
        guard let blocks = content as? [[String: Any]] else { return }
        let text = texts(blocks, types: ["text"])
        if !text.isEmpty { builder.reply(text) }
        for block in blocks where (block["type"] as? String) == "tool_use" {
            let name = block["name"] as? String ?? "tool"
            builder.tool(name)
            if ["Edit", "Write", "MultiEdit", "NotebookEdit"].contains(name) { builder.patchCount += 1 }
            let input = block["input"] as? [String: Any] ?? [:]
            for key in ["file_path", "notebook_path"] {
                if let path = input[key] as? String { builder.file(path) }
            }
        }
    }
}

final class LineReader {
    private let handle: FileHandle
    private let chunk = 256 * 1024

    init?(url: URL) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        self.handle = handle
    }

    deinit { try? handle.close() }

    func firstLines(_ count: Int) -> [Data] {
        var lines: [Data] = []
        var buffer = Data()
        while lines.count < count, let data = try? handle.read(upToCount: chunk), !data.isEmpty {
            buffer.append(data)
            var start = buffer.startIndex
            while lines.count < count, let newline = buffer[start...].firstIndex(of: 0x0A) {
                if newline > start { lines.append(buffer.subdata(in: start..<newline)) }
                start = buffer.index(after: newline)
            }
            buffer = buffer.subdata(in: start..<buffer.endIndex)
        }
        if lines.count < count, !buffer.isEmpty { lines.append(buffer) }
        return lines
    }

    func forEachLine(_ body: (Data) -> Void) {
        var buffer = Data()
        while let data = try? handle.read(upToCount: chunk), !data.isEmpty {
            buffer.append(data)
            var start = buffer.startIndex
            while let newline = buffer[start...].firstIndex(of: 0x0A) {
                if newline > start { body(buffer.subdata(in: start..<newline)) }
                start = buffer.index(after: newline)
            }
            buffer = buffer.subdata(in: start..<buffer.endIndex)
        }
        if !buffer.isEmpty { body(buffer) }
    }
}

enum ChatRedaction {
    private static let patterns: [(NSRegularExpression, String)] = [
        (#"(?m)\b([A-Za-z0-9_]*(?:KEY|TOKEN|SECRET|PASSWORD|PASSWD)[A-Za-z0-9_]*)\s*[=:]\s*['"]?[^\s'"]+"#, "$1=[redacted]"),
        (#"\bsk-[A-Za-z0-9_\-]{12,}"#, "[redacted]"),
        (#"\bgh[pousr]_[A-Za-z0-9]{20,}"#, "[redacted]"),
        (#"\bgithub_pat_[A-Za-z0-9_]{20,}"#, "[redacted]"),
        (#"\bxox[abprs]-[A-Za-z0-9\-]{10,}"#, "[redacted]"),
        (#"\bAKIA[0-9A-Z]{16}\b"#, "[redacted]"),
        (#"\beyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}"#, "[redacted]"),
        (#"(?i)\bbearer\s+[A-Za-z0-9._\-]{16,}"#, "Bearer [redacted]"),
        (#"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#, "[email]"),
    ].compactMap { pattern, template in
        (try? NSRegularExpression(pattern: pattern)).map { ($0, template) }
    }

    static func redact(_ text: String) -> (text: String, removed: Int) {
        guard !text.isEmpty else { return (text, 0) }
        var result = text
        var removed = 0
        for (regex, template) in patterns {
            let range = NSRange(result.startIndex..., in: result)
            let matches = regex.matches(in: result, range: range)
            guard !matches.isEmpty else { continue }
            removed += matches.reduce(0) { $0 + $1.range.length }
            result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: template)
        }
        return (result, removed)
    }
}
