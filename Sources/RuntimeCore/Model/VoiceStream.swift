import Base
import Foundation

public enum VoiceDelta: Sendable, Equatable {
    case text(String)
    /// The provider's own end of a text block, so a chunker can flush before a trailing tool call finishes (~6 s for `draw`).
    case textBlockEnded
    /// Emitted once, complete: argument fragments split mid-token.
    case toolCall(name: String, json: String)
    /// The name only, before arguments stream, so the turn learns a `recall` is coming before text goes to speech.
    case toolCallStarted(name: String)
    /// The provider's stop reason verbatim, so a `max_tokens` cut is distinguishable from a clean end.
    case finished(stopReason: String?)
    case providerError(String)
    /// A block or delta kind with no case here (e.g. `thinking`); counted so an empty-looking 200 can be diagnosed.
    case unknown(kind: String)
    /// Its own case: the usage chunk arrives after the finish reason.
    case usage(VoiceUsage)
}

public enum VoiceStream {

    /// Unknown event types (ping, message_start, response.created) are skipped, not failures.
    public static func events(
        from lines: AsyncThrowingStream<String, Error>,
        wireFormat: VoiceCredential.WireFormat
    ) -> AsyncThrowingStream<VoiceDelta, Error> {
        switch wireFormat {
        case .anthropicMessages: return anthropicEvents(from: lines)
        case .openAIResponses, .chatGPTResponses: return openAIEvents(from: lines)
        case .openAIChatCompletions: return chatCompletionsEvents(from: lines)
        }
    }

    // MARK: - One raw SSE frame

    private struct SSEFrame {
        let event: String?
        let data: String
    }

    private static func frames(from lines: AsyncThrowingStream<String, Error>) -> AsyncThrowingStream<SSEFrame, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var currentEvent: String?
                var dataLines: [String] = []
                do {
                    for try await line in lines {
                        if line.isEmpty {
                            if !dataLines.isEmpty {
                                continuation.yield(SSEFrame(event: currentEvent, data: dataLines.joined(separator: "\n")))
                            }
                            currentEvent = nil
                            dataLines = []
                            continue
                        }
                        if line.hasPrefix("event:") {
                            // An `event:` line also closes the frame: `URLSession.bytes(for:).lines` drops the blank-line terminators.
                            if !dataLines.isEmpty {
                                continuation.yield(SSEFrame(
                                    event: currentEvent, data: dataLines.joined(separator: "\n")))
                                dataLines = []
                            }
                            currentEvent = String(line.dropFirst("event:".count)).trimmingCharacters(in: .whitespaces)
                        } else if line.hasPrefix("data:") {
                            dataLines.append(String(line.dropFirst("data:".count)).trimmingCharacters(in: .whitespaces))
                        }
                    }
                    // Flush the last buffered frame when the stream ends without a blank line.
                    if !dataLines.isEmpty {
                        continuation.yield(SSEFrame(event: currentEvent, data: dataLines.joined(separator: "\n")))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Anthropic Messages

    /// Tested against captured bytes in `Tests/Fixtures/sse/anthropic-*.txt`.
    private static func anthropicEvents(from lines: AsyncThrowingStream<String, Error>) -> AsyncThrowingStream<VoiceDelta, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                // `partial_json` arrives fragmented mid-token, so it is assembled, never parsed as it grows.
                var toolNames: [Int: String] = [:]
                var toolBuffers: [Int: String] = [:]
                // So `content_block_stop` can tell a text block's end from a tool_use block's.
                var textBlockIndices: Set<Int> = []
                // Set by `message_delta`, the only frame carrying the stop reason; it precedes `message_stop`.
                var stopReason: String?
                do {
                    for try await frame in frames(from: lines) {
                        guard let data = frame.data.data(using: .utf8),
                              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                              let type = root["type"] as? String
                        else { continue } // malformed or non-JSON frame: skip, don't falter

                        switch type {
                        case "content_block_start":
                            guard let index = root["index"] as? Int,
                                  let block = root["content_block"] as? [String: Any]
                            else { continue }
                            switch block["type"] as? String {
                            case "tool_use":
                                guard let name = block["name"] as? String else { continue }
                                toolNames[index] = name
                                toolBuffers[index] = ""
                                continuation.yield(.toolCallStarted(name: name))
                            case "text":
                                textBlockIndices.insert(index)
                            default:
                                // Named rather than skipped, so an all-unknown response differs from an empty one.
                                continuation.yield(.unknown(kind: block["type"] as? String ?? "unnamed"))
                                continue
                            }

                        case "content_block_delta":
                            guard let index = root["index"] as? Int,
                                  let delta = root["delta"] as? [String: Any]
                            else { continue }
                            switch delta["type"] as? String {
                            case "text_delta":
                                if let text = delta["text"] as? String, !text.isEmpty {
                                    continuation.yield(.text(text))
                                }
                            case "input_json_delta":
                                if let partial = delta["partial_json"] as? String {
                                    toolBuffers[index, default: ""] += partial
                                }
                            default:
                                continuation.yield(.unknown(kind: delta["type"] as? String ?? "unnamed"))
                                continue
                            }

                        case "content_block_stop":
                            guard let index = root["index"] as? Int else { continue }
                            if let name = toolNames.removeValue(forKey: index) {
                                let json = toolBuffers.removeValue(forKey: index) ?? ""
                                continuation.yield(.toolCall(name: name, json: json))
                            } else if textBlockIndices.remove(index) != nil {
                                continuation.yield(.textBlockEnded)
                            }

                        case "message_delta":
                            if let delta = root["delta"] as? [String: Any] {
                                stopReason = delta["stop_reason"] as? String
                            }

                        case "message_stop":
                            continuation.yield(.finished(stopReason: stopReason))

                        case "error":
                            let message = (root["error"] as? [String: Any])?["message"] as? String
                                ?? "unrecognised provider error"
                            continuation.yield(.providerError(message))

                        default:
                            continue
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - OpenAI Responses

    /// Unverified: built against the documented Responses shape, not a recorded capture.
    private static func openAIEvents(from lines: AsyncThrowingStream<String, Error>) -> AsyncThrowingStream<VoiceDelta, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                // Arguments are trustworthy only once `.done` confirms the item.
                var toolNames: [Int: String] = [:]
                var toolBuffers: [Int: String] = [:]
                do {
                    for try await frame in frames(from: lines) {
                        guard let data = frame.data.data(using: .utf8),
                              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                              let type = root["type"] as? String
                        else { continue }

                        switch type {
                        case "response.output_text.delta":
                            if let delta = root["delta"] as? String, !delta.isEmpty {
                                continuation.yield(.text(delta))
                            }

                        case "response.output_text.done":
                            continuation.yield(.textBlockEnded)

                        case "response.output_item.added":
                            guard let index = root["output_index"] as? Int,
                                  let item = root["item"] as? [String: Any],
                                  item["type"] as? String == "function_call",
                                  let name = item["name"] as? String
                            else { continue }
                            toolNames[index] = name
                            toolBuffers[index] = ""
                            continuation.yield(.toolCallStarted(name: name))

                        case "response.function_call_arguments.delta":
                            guard let index = root["output_index"] as? Int,
                                  let delta = root["delta"] as? String
                            else { continue }
                            toolBuffers[index, default: ""] += delta

                        case "response.function_call_arguments.done":
                            guard let index = root["output_index"] as? Int,
                                  let name = toolNames.removeValue(forKey: index)
                            else { continue }
                            let json = toolBuffers.removeValue(forKey: index) ?? ""
                            continuation.yield(.toolCall(name: name, json: json))

                        // `max_output_tokens` ends with `response.incomplete`, carrying the same `response`.
                        case "response.completed", "response.incomplete":
                            let response = root["response"] as? [String: Any]
                            let status = response?["status"] as? String
                            let stopReason: String?
                            if status == "incomplete" {
                                stopReason = (response?["incomplete_details"] as? [String: Any])?["reason"] as? String
                                    ?? "incomplete"
                            } else {
                                stopReason = status
                            }
                            continuation.yield(.finished(stopReason: stopReason))

                        case "response.failed", "error":
                            let message = errorMessage(from: root) ?? "unrecognised provider error"
                            continuation.yield(.providerError(message))

                        default:
                            continue
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func errorMessage(from root: [String: Any]) -> String? {
        if let error = root["error"] as? [String: Any], let message = error["message"] as? String {
            return message
        }
        if let response = root["response"] as? [String: Any],
           let error = response["error"] as? [String: Any],
           let message = error["message"] as? String {
            return message
        }
        return nil
    }

    // MARK: - OpenAI-compatible Chat Completions

    /// `.unknown` counts frames with no case here rather than discarding them.
    private static func chatCompletionsEvents(
        from lines: AsyncThrowingStream<String, Error>
    ) -> AsyncThrowingStream<VoiceDelta, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                // Held: `[DONE]` ends the stream, and the reason arrives one frame earlier.
                var stopReason: String?
                var textBlockOpen = false
                // Accumulated by index: interleaved fragments would otherwise glue one call's arguments onto another's name.
                var toolNames: [Int: String] = [:]
                var toolArguments: [Int: String] = [:]
                do {
                    // Read lines, not `frames`: chat completions has no `event:` lines and the blank lines are dropped, so no frame would close.
                    for try await line in lines {
                        let trimmed = line.trimmingCharacters(in: .whitespaces)
                        guard trimmed.hasPrefix("data:") else { continue }
                        let payload = String(trimmed.dropFirst("data:".count))
                            .trimmingCharacters(in: .whitespaces)

                        if payload == "[DONE]" {
                            continuation.yield(.finished(stopReason: stopReason))
                            continue
                        }
                        guard let data = payload.data(using: .utf8),
                              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                        else { continue }

                        if let message = errorMessage(from: root) {
                            continuation.yield(.providerError(message))
                            continue
                        }
                        // Before the choices guard: the usage chunk has no choices and is not an unknown frame.
                        var sawUsage = false
                        if let usage = VoiceUsage(chatCompletionsJSON: root["usage"]) {
                            continuation.yield(.usage(usage))
                            sawUsage = true
                        }
                        guard let choice = (root["choices"] as? [[String: Any]])?.first else {
                            if !sawUsage {
                                continuation.yield(.unknown(kind: "chat.completion.chunk/no-choices"))
                            }
                            continue
                        }
                        if let delta = choice["delta"] as? [String: Any] {
                            // The opening frame's empty string would count as a chunk in `EmptyDiagnosis`.
                            if let text = delta["content"] as? String, !text.isEmpty {
                                continuation.yield(.text(text))
                                textBlockOpen = true
                            }
                            for call in (delta["tool_calls"] as? [[String: Any]]) ?? [] {
                                guard let index = call["index"] as? Int,
                                      let function = call["function"] as? [String: Any]
                                else { continue }
                                if let name = function["name"] as? String, !name.isEmpty {
                                    if toolNames[index] == nil {
                                        continuation.yield(.toolCallStarted(name: name))
                                    }
                                    toolNames[index] = name
                                }
                                if let arguments = function["arguments"] as? String {
                                    toolArguments[index, default: ""] += arguments
                                }
                            }
                        }
                        if let reason = choice["finish_reason"] as? String {
                            stopReason = reason
                            if textBlockOpen {
                                continuation.yield(.textBlockEnded)
                                textBlockOpen = false
                            }
                            // Emitted once, complete: `arguments` arrives fragmented mid-token.
                            if reason == "tool_calls" {
                                for index in toolNames.keys.sorted() {
                                    guard let name = toolNames[index] else { continue }
                                    continuation.yield(.toolCall(
                                        name: name, json: toolArguments[index] ?? ""))
                                }
                                toolNames = [:]
                                toolArguments = [:]
                            }
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

}

extension VoiceStream {
    /// Checks both `type` and `code` because a provider may drop either one.
    public static func isContentFilter(_ body: String) -> Bool {
        for raw in body.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("data:") else { continue }
            let payload = String(line.dropFirst("data:".count))
                .trimmingCharacters(in: .whitespaces)
            guard let data = payload.data(using: .utf8),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let error = root["error"] as? [String: Any]
            else { continue }
            if error["type"] as? String == "content_filter_error" { return true }
            if error["code"] as? String == "content_filter" { return true }
        }
        return false
    }
}
