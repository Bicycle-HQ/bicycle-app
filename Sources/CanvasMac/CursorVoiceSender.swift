import Base
import Runtime
import Work
import Foundation

/// Runs on a dedicated `DispatchQueue`, never a `Task`: a Cursor run has no maximum duration and must not hold a cooperative-pool thread.
struct CursorVoiceSender: VoiceStreaming {
    let repoPath: String
    let model: String

    private static let queue = DispatchQueue(
        label: "com.canvas.cursor-voice", qos: .userInitiated, attributes: .concurrent)

    func stream(_ request: HTTPRequest) -> AsyncThrowingStream<String, Error> {
        stream(request, spoken: nil)
    }

    func stream(_ httpRequest: HTTPRequest, spoken: SpokenReplyContext?) -> AsyncThrowingStream<String, Error> {
        let request = httpRequest.urlRequest
        return AsyncThrowingStream { continuation in
            let cancel = ProcessRunner.CancelToken()
            Self.queue.async {
                do {
                    guard let binary = CursorRunner.defaultCandidateBinaries()
                        .first(where: { FileManager.default.isExecutableFile(atPath: $0) })
                    else {
                        throw CursorVoiceSenderError.binaryNotFound
                    }
                    let prompt = try Self.prompt(from: request)
                    let args = CursorRunner.voiceArguments(model: model, prompt: prompt.text)

                    let bridge = CursorVoiceBridge.Stream(allowedNames: prompt.allowedNames)
                    let output = try ProcessRunner.run(
                        binary: binary,
                        args: args,
                        idleTimeout: 300,
                        readerGrace: 15,
                        label: ProcessRunner.lookupLabel,
                        input: .devNull,
                        currentDirectory: URL(fileURLWithPath: repoPath, isDirectory: true),
                        cancellation: cancel,
                        onStdoutLine: { line in
                            for chunk in bridge.consume(line: line) {
                                continuation.yield(chunk)
                            }
                        }
                    )
                    if output.status != 0 {
                        let stderr = String(decoding: output.stderr, as: UTF8.self)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        throw CursorVoiceSenderError.agentFailed(
                            status: output.status,
                            detail: stderr.isEmpty ? "cursor-agent exited \(output.status)" : stderr)
                    }
                    for chunk in bridge.finish() {
                        continuation.yield(chunk)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                cancel.cancel()
            }
        }
    }

    private enum CursorVoiceSenderError: LocalizedError {
        case binaryNotFound
        case malformedRequest
        case agentFailed(status: Int32, detail: String)

        var errorDescription: String? {
            switch self {
            case .binaryNotFound:
                return "cursor-agent was not found; install the Cursor CLI or add it to PATH."
            case .malformedRequest:
                return "Could not read the voice request for Cursor."
            case let .agentFailed(status, detail):
                return "cursor-agent failed (\(status)): \(detail)"
            }
        }
    }

    private struct Prompt {
        var text: String
        var allowedNames: Set<String>
    }

    private static func prompt(from request: URLRequest) throws -> Prompt {
        guard let body = request.httpBody,
              let json = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              let messages = json["messages"] as? [[String: Any]]
        else { throw CursorVoiceSenderError.malformedRequest }

        var parts: [String] = []
        for message in messages {
            let role = (message["role"] as? String) ?? "user"
            let content = messageContent(message["content"])
            guard !content.isEmpty else { continue }
            parts.append("\(role.uppercased()):\n\(content)")
        }
        let tools = json["tools"] as? [[String: Any]] ?? []
        let allowed = CursorVoiceBridge.canvasNames(in: tools)
        if !tools.isEmpty,
           let toolsData = try? JSONSerialization.data(withJSONObject: tools, options: [.sortedKeys]),
           let toolsText = String(data: toolsData, encoding: .utf8) {
            parts.append(CursorVoiceBridge.toolPrompt(listing: toolsText, allowedNames: allowed))
        }
        return Prompt(text: parts.joined(separator: "\n\n"), allowedNames: Set(allowed))
    }

    private static func messageContent(_ value: Any?) -> String {
        switch value {
        case let text as String:
            return text
        case let blocks as [[String: Any]]:
            return blocks.compactMap { block -> String? in
                switch block["type"] as? String {
                case "text": return block["text"] as? String
                case "image_url": return "[image]"
                default: return nil
                }
            }.joined(separator: "\n")
        default:
            return ""
        }
    }
}
