import Foundation

/// A line split across two reads is held as a partial tail until the next chunk.
public final class LogRing: @unchecked Sendable {
    private let lock = NSLock()
    private let capacity: Int
    private var lines: [String] = []
    private var partial = Data()
    private var lineHandler: (@Sendable (String) -> Void)?

    public init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    public var onLine: (@Sendable (String) -> Void)? {
        get { lock.withLock { lineHandler } }
        set { lock.withLock { lineHandler = newValue } }
    }

    public func append(_ data: Data) {
        let (completed, handler): ([String], (@Sendable (String) -> Void)?) = lock.withLock {
            partial.append(data)
            var completed: [String] = []
            while let newline = partial.firstIndex(of: 0x0A) {
                var line = String(decoding: partial[partial.startIndex..<newline], as: UTF8.self)
                if line.hasSuffix("\r") { line.removeLast() }
                completed.append(line)
                partial.removeSubrange(partial.startIndex...newline)
            }
            lines.append(contentsOf: completed)
            if lines.count > capacity { lines.removeFirst(lines.count - capacity) }
            return (completed, lineHandler)
        }
        if let handler { completed.forEach(handler) }
    }

    public func last(_ count: Int) -> [String] {
        lock.withLock { Array(lines.suffix(max(0, count))) }
    }
}
