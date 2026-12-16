import Base
import Foundation
import Synchronization

/// A refused call (`.refused`) is where `WorkingMemoryPass` tries the board agent's direct route once.
public enum MemoryManagerCall {

    public static let characterCapStopReason = "canvas_character_cap"

    /// The ChatGPT account route takes no output limit, so the text is cut client-side at `characterCap`.
    public static func read(lines: AsyncThrowingStream<String, Error>, wireFormat: VoiceCredential.WireFormat,
                             provider: String, characterCap: Int?) async -> Result<ModelReply, ModelCallFailure> {
        let raw = RawLines()
        let capsCharacters = wireFormat == .chatGPTResponses
        do {
            var text = ""
            var stopReason: String?
            for try await delta in VoiceStream.events(from: tee(lines, into: raw), wireFormat: wireFormat) {
                switch delta {
                case let .text(chunk):
                    text += chunk
                    if capsCharacters, let characterCap, text.count > characterCap {
                        let usage = usage(fromSSE: raw.lines)
                        return .success(ModelReply(text: text, stopReason: characterCapStopReason,
                                                           inputTokens: usage.input, outputTokens: usage.output))
                    }
                case let .finished(reason):
                    stopReason = reason
                case let .providerError(message):
                    if VoiceStream.isContentFilter(raw.lines.joined(separator: "\n")) {
                        return .failure(.refused(provider: provider, message: message))
                    }
                    return .failure(.transport(message))
                case .textBlockEnded, .toolCall, .toolCallStarted, .unknown, .usage:
                    continue
                }
            }
            if stopReason == "refusal" {
                return .failure(.refused(provider: provider, message: "the model stopped with a refusal"))
            }
            let usage = usage(fromSSE: raw.lines)
            return .success(ModelReply(text: text, stopReason: stopReason,
                                               inputTokens: usage.input, outputTokens: usage.output))
        } catch {
            if Task.isCancelled { return .failure(.cancelled) }
            return .failure(.transport(error.localizedDescription))
        }
    }

    /// `max_tokens` (Anthropic), `length` (chat completions), `max_output_tokens` (Responses), or the client cap.
    public static func isTruncated(stopReason: String?) -> Bool {
        stopReason == "max_tokens" || stopReason == "length" || stopReason == "max_output_tokens"
            || stopReason == characterCapStopReason
    }

    /// Read from raw SSE because `VoiceStream` does not surface usage. Anthropic cached input is added to input.
    public static func usage(fromSSE lines: [String]) -> (input: Int?, output: Int?) {
        var input: Int?
        var output: Int?
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("data:") else { continue }
            let payload = trimmed.dropFirst("data:".count).trimmingCharacters(in: .whitespaces)
            guard payload.contains("usage"),
                  let root = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
            else { continue }

            if let message = root["message"] as? [String: Any], let usage = message["usage"] as? [String: Any] {
                let parts = ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"]
                    .compactMap { usage[$0] as? Int }
                if !parts.isEmpty { input = parts.reduce(0, +) }
                if let count = usage["output_tokens"] as? Int { output = count }
            }
            if let response = root["response"] as? [String: Any], let usage = response["usage"] as? [String: Any] {
                if let count = usage["input_tokens"] as? Int { input = count }
                if let count = usage["output_tokens"] as? Int { output = count }
            }
            if let usage = root["usage"] as? [String: Any] {
                if let count = usage["output_tokens"] as? Int { output = count }
                if let count = usage["prompt_tokens"] as? Int { input = count }
                if let count = usage["completion_tokens"] as? Int { output = count }
            }
        }
        return (input, output)
    }

    private final class RawLines: Sendable {
        private let stored = Mutex<[String]>([])

        func append(_ line: String) {
            stored.withLock { $0.append(line) }
        }

        var lines: [String] {
            stored.withLock { $0 }
        }
    }

    /// Ending the returned stream cancels the read of `lines`.
    private static func tee(_ lines: AsyncThrowingStream<String, Error>,
                            into raw: RawLines) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await line in lines {
                        raw.append(line)
                        continuation.yield(line)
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
