import Foundation
import Base

/// Raw SSE lines come back as `llm.line` unchanged, so `ReplyProcessor` filters run as on HTTP. A
/// chain failing before its first line retries on `fallback`.
public struct BicycleChainSender: VoiceStreaming {
    private let fallback: any VoiceStreaming
    private let session: BicycleCloudSpeechSession
    private let isEnabled: @Sendable () -> Bool

    /// `isEnabled` is read on every call.
    public init(fallback: any VoiceStreaming, session: BicycleCloudSpeechSession,
                isEnabled: @escaping @Sendable () -> Bool) {
        self.fallback = fallback
        self.session = session
        self.isEnabled = isEnabled
    }

    public func stream(_ request: HTTPRequest) -> AsyncThrowingStream<String, Error> {
        fallback.stream(request)
    }

    public func stream(_ request: HTTPRequest, spoken: SpokenReplyContext?)
        -> AsyncThrowingStream<String, Error> {
        guard let spoken, let body = request.body, isEnabled() else {
            return fallback.stream(request)
        }
        let fallback = self.fallback
        let session = self.session
        return AsyncThrowingStream { continuation in
            let task = Task {
                guard let lines = await session.generate(request: body, filters: spoken.filters) else {
                    await Self.forward(fallback.stream(request), to: continuation)
                    return
                }
                var handedOn = 0
                do {
                    for try await line in lines {
                        handedOn += 1
                        continuation.yield(line)
                    }
                    continuation.finish()
                } catch let failure as BicycleChainFailure where handedOn == 0 && !Task.isCancelled {
                    Self.trace("chain failed before its first line, retrying on the HTTP path — \(failure.message)")
                    await Self.forward(fallback.stream(request), to: continuation)
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func forward(_ lines: AsyncThrowingStream<String, Error>,
                                to continuation: AsyncThrowingStream<String, Error>.Continuation) async {
        do {
            for try await line in lines { continuation.yield(line) }
            continuation.finish()
        } catch {
            continuation.finish(throwing: error)
        }
    }

    private static func trace(_ message: String) {
        FileHandle.standardError.write(Data("[canvas voice] Bicycle \(message)\n".utf8))
    }
}
