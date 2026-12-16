import Base
import Runtime
import KnowledgeBase
import Foundation

/// Traces working memory lines and keeps them, in order.
public final class SeedLineRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _lines: [String] = []

    public init() {}

    public var lines: [String] { lock.lock(); defer { lock.unlock() }; return _lines }

    public func trace(_ line: String) {
        Trace.line(line)
        lock.lock(); _lines.append(line); lock.unlock()
    }
}
