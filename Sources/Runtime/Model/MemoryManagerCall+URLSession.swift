import Base
import Foundation
import RuntimeCore

extension MemoryManagerCall {
    static func lineStream(_ bytes: URLSession.AsyncBytes, traceID: String) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await line in bytes.lines {
                        ModelTrace.line(traceID, line)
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
