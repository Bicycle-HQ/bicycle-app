import Base
import Foundation

/// Turns `cursor-agent` stream-json text into the OpenAI chat-completions SSE `VoiceStream` reads.
/// Cursor has no HTTP tool calling, so a tool is one line `CANVAS_TOOL {"name":…,"arguments":{…}}`;
/// allowed names are this request's tools, not `VoiceTool.all`.
public enum CursorVoiceBridge {

    public static let marker = "CANVAS_TOOL"

    public static func canvasNames(in tools: [[String: Any]]) -> [String] {
        let allowed = Set(VoiceTool.all.map(\.name))
        var seen = Set<String>()
        var names: [String] = []
        for tool in tools {
            let name = (tool["function"] as? [String: Any])?["name"] as? String
                ?? tool["name"] as? String
            guard let name, allowed.contains(name), seen.insert(name).inserted else { continue }
            names.append(name)
        }
        return names
    }

    public static func toolPrompt(listing: String, allowedNames: [String]) -> String {
        let names = allowedNames.joined(separator: ", ")
        return """
        TOOLS (OpenAI chat/completions shape; Bicycle executes them):
        \(listing)

        When a turn needs one of these Bicycle tools, emit one line exactly, \
        with no markdown:

        \(marker) {"name":"<tool>","arguments":{...}}

        Allowed names: \(names).
        Bicycle runs that line as a structured tool call, the same way the \
        OpenAI and Claude routes do. Do not describe the call instead of \
        emitting it. You may speak before or after the line.
        """
    }

    /// Call `finish()` when the CLI exits to emit any tool calls and `[DONE]`.
    public final class Stream: @unchecked Sendable {
        private let lock = NSLock()
        private var partial = ""
        private var lastFinished = ""
        private var extractor: Extractor
        private var tools: [ToolCall] = []

        public init(allowedNames: Set<String>) {
            extractor = Extractor(allowedNames: allowedNames)
        }

        public func consume(line: String) -> [String] {
            guard let piece = Self.assistantPiece(from: line) else { return [] }
            lock.lock()
            defer { lock.unlock() }
            let text = unspoken(piece)
            guard !text.isEmpty else { return [] }
            let fed = extractor.feed(text)
            tools.append(contentsOf: fed.tools)
            guard let sse = Self.contentSSE(fed.speech) else { return [] }
            return [sse]
        }

        /// A `timestamp_ms` line is partial text, a `model_call_id` line repeats it and is ignored, and
        /// a finished line ends the message.
        /// Only the unspoken tail of a finished line is spoken, so a split `CANVAS_TOOL` still joins.
        private func unspoken(_ piece: AssistantPiece) -> String {
            switch piece {
            case .flush:
                return ""
            case .delta(let raw):
                if raw.hasPrefix(partial) {
                    let addition = String(raw.dropFirst(partial.count))
                    partial = raw
                    return addition
                }
                partial += raw
                return raw
            case .finished(let full):
                let spoken = partial.isEmpty ? lastFinished : partial
                partial = ""
                lastFinished = full
                if full.hasPrefix(spoken) { return String(full.dropFirst(spoken.count)) }
                if spoken.hasPrefix(full) { return "" }
                return full
            }
        }

        public func finish() -> [String] {
            lock.lock()
            defer { lock.unlock() }
            let leftover = extractor.finish()
            tools.append(contentsOf: leftover.tools)
            var lines: [String] = []
            if let sse = Self.contentSSE(leftover.speech) { lines.append(sse) }
            if let sse = Self.toolCallsSSE(tools) { lines.append(sse) }
            lines.append("data: [DONE]")
            lines.append("")
            return lines
        }

        private enum AssistantPiece {
            case delta(String)
            case flush
            case finished(String)
        }

        private static func assistantPiece(from line: String) -> AssistantPiece? {
            guard let data = line.data(using: .utf8),
                  let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  event["type"] as? String == "assistant",
                  let message = event["message"] as? [String: Any],
                  let content = message["content"] as? [[String: Any]]
            else { return nil }
            let text = content.compactMap { block -> String? in
                guard block["type"] as? String == "text" else { return nil }
                return block["text"] as? String
            }.joined()
            if event["model_call_id"] != nil { return .flush }
            if event["timestamp_ms"] != nil { return .delta(text) }
            return .finished(text)
        }

        private static func contentSSE(_ text: String) -> String? {
            guard !text.isEmpty else { return nil }
            return sse(["choices": [["delta": ["content": text]]]])
        }

        private static func toolCallsSSE(_ tools: [ToolCall]) -> String? {
            guard !tools.isEmpty else { return nil }
            let calls: [[String: Any]] = tools.enumerated().map { index, tool in
                ["index": index,
                 "function": ["name": tool.name, "arguments": tool.argumentsJSON]]
            }
            return sse(["choices": [["delta": ["tool_calls": calls],
                                     "finish_reason": "tool_calls"]]])
        }

        private static func sse(_ payload: [String: Any]) -> String? {
            guard JSONSerialization.isValidJSONObject(payload),
                  let data = try? JSONSerialization.data(withJSONObject: payload),
                  let text = String(data: data, encoding: .utf8)
            else { return nil }
            return "data: \(text)"
        }
    }

    struct ToolCall: Sendable, Equatable {
        var name: String
        var argumentsJSON: String
    }

    struct Piece {
        var speech: String
        var tools: [ToolCall]
    }

    struct Extractor {
        let allowedNames: Set<String>
        private var hold = ""

        init(allowedNames: Set<String>) {
            self.allowedNames = allowedNames
        }

        mutating func feed(_ text: String) -> Piece {
            hold += text
            return drain(finishing: false)
        }

        mutating func finish() -> Piece {
            let piece = drain(finishing: true)
            hold = ""
            return piece
        }

        mutating func drain(finishing: Bool) -> Piece {
            var speech = ""
            var tools: [ToolCall] = []
            while let range = standaloneMarkerRange(in: hold) {
                speech += hold[..<range.lowerBound]
                var rest = hold[range.upperBound...]
                if rest.first == ":" { rest = rest.dropFirst() }
                let jsonStart = rest.drop(while: { $0.isWhitespace })
                guard jsonStart.first == "{" else {
                    if jsonStart.isEmpty && !finishing {
                        hold = String(hold[range.lowerBound...])
                        return Piece(speech: speech, tools: tools)
                    }
                    // Mentioned in prose, or the turn ended before a body.
                    speech += String(hold[range.lowerBound..<range.upperBound])
                    hold = String(hold[range.upperBound...])
                    continue
                }
                guard let jsonEnd = jsonObjectEnd(String(jsonStart)) else {
                    if finishing {
                        speech += String(hold[range.lowerBound...])
                        hold = ""
                        return Piece(speech: speech, tools: tools)
                    }
                    hold = String(hold[range.lowerBound...])
                    return Piece(speech: speech, tools: tools)
                }
                let jsonText = String(jsonStart.prefix(jsonEnd))
                if let tool = parseEnvelope(jsonText, allowedNames: allowedNames) {
                    tools.append(tool)
                }
                hold = String(jsonStart.dropFirst(jsonEnd))
            }
            if finishing {
                speech += hold
                hold = ""
                return Piece(speech: speech, tools: tools)
            }
            if let holdFrom = possibleMarkerStart(in: hold) {
                speech += hold[..<holdFrom]
                hold = String(hold[holdFrom...])
            } else {
                speech += hold
                hold = ""
            }
            return Piece(speech: speech, tools: tools)
        }
    }

    static func standaloneMarkerRange(in text: String) -> Range<String.Index>? {
        var search = text.startIndex
        while search < text.endIndex {
            guard let range = text.range(of: marker, range: search..<text.endIndex) else { return nil }
            let lineStart = text[..<range.lowerBound].lastIndex(of: "\n")
                .map { text.index(after: $0) } ?? text.startIndex
            if text[lineStart..<range.lowerBound].allSatisfy({ $0 == " " || $0 == "\t" }) {
                return range
            }
            search = range.upperBound
        }
        return nil
    }

    /// Length in `Character`s; nil until the object closes.
    static func jsonObjectEnd(_ text: String) -> Int? {
        guard text.first == "{" else { return nil }
        var depth = 0
        var inString = false
        var escape = false
        var count = 0
        for ch in text {
            count += 1
            if inString {
                if escape { escape = false }
                else if ch == "\\" { escape = true }
                else if ch == "\"" { inString = false }
                continue
            }
            if ch == "\"" { inString = true }
            else if ch == "{" { depth += 1 }
            else if ch == "}" {
                depth -= 1
                if depth == 0 { return count }
            }
        }
        return nil
    }

    static func parseEnvelope(_ json: String, allowedNames: Set<String>) -> ToolCall? {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = object["name"] as? String,
              allowedNames.contains(name)
        else { return nil }
        let argumentsJSON: String
        if let text = object["arguments"] as? String {
            argumentsJSON = text
        } else if let args = object["arguments"], JSONSerialization.isValidJSONObject(args),
                  let encoded = try? JSONSerialization.data(withJSONObject: args),
                  let text = String(data: encoded, encoding: .utf8) {
            argumentsJSON = text
        } else {
            argumentsJSON = "{}"
        }
        return ToolCall(name: name, argumentsJSON: argumentsJSON)
    }

    /// Where the last line is whitespace plus a prefix of `marker`, so a later chunk can complete it.
    static func possibleMarkerStart(in text: String) -> String.Index? {
        let lineStart = text.lastIndex(of: "\n").map { text.index(after: $0) } ?? text.startIndex
        let trimmedStart = text[lineStart...].drop(while: { $0 == " " || $0 == "\t" }).startIndex
        let trimmed = text[trimmedStart...]
        guard !trimmed.isEmpty, marker.hasPrefix(String(trimmed)) else { return nil }
        return trimmedStart
    }
}
