import Base
import Foundation
import Synchronization

/// Batched: sent once `maxBatch` lines wait or `delay` after the first, whichever is first.
public final class HostTracer: Tracer, Sendable {
    public typealias Send = @Sendable (CoreCommand) -> Void

    private let send: Send
    private let maxBatch: Int
    private let delay: Duration
    private let enabled: Atomic<Bool>
    private let state = Mutex<(lines: [String], flushScheduled: Bool)>(([], false))

    public init(enabled: Bool = true, maxBatch: Int = 50, delay: Duration = .milliseconds(100), send: @escaping Send) {
        self.send = send
        self.maxBatch = max(1, maxBatch)
        self.delay = delay
        self.enabled = Atomic(enabled)
    }

    public var isEnabled: Bool { enabled.load(ordering: .relaxed) }

    public func setEnabled(_ value: Bool) { enabled.store(value, ordering: .relaxed) }

    public func write(_ line: String) {
        let trimmed = line.hasSuffix("\n") ? String(line.dropLast()) : line
        let (full, schedule) = state.withLock { s -> ([String]?, Bool) in
            s.lines.append(trimmed)
            if s.lines.count >= maxBatch {
                defer { s.lines.removeAll() }
                return (s.lines, false)
            }
            guard !s.flushScheduled else { return (nil, false) }
            s.flushScheduled = true
            return (nil, true)
        }
        if let full { send(.trace(full)) }
        if schedule {
            let delay = delay
            Task { [weak self] in
                try? await sleepWithoutStalling(for: delay)
                self?.flush()
            }
        }
    }

    public func flush() {
        let lines = state.withLock { s -> [String] in
            s.flushScheduled = false
            defer { s.lines.removeAll() }
            return s.lines
        }
        if !lines.isEmpty { send(.trace(lines)) }
    }
}

public struct HostProductEvents: ProductEventSink {
    public typealias Send = @Sendable (CoreCommand) -> Void
    private let send: Send

    public init(send: @escaping Send) {
        self.send = send
    }

    public func capture(_ event: String, properties: [String: ProductEventValue]) {
        send(.analytics(event: event, props: .object(properties.mapValues(Self.json))))
    }

    static func json(_ value: ProductEventValue) -> JSONValue {
        switch value {
        case let .string(text): return .string(text)
        case let .int(number): return .number(Double(number))
        case let .double(number): return .number(number)
        case let .bool(flag): return .bool(flag)
        case let .strings(texts): return .array(texts.map { .string($0) })
        case let .json(text):
            // Structured, as the Mac sends it; text that is not JSON goes as text.
            return (try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))) ?? .string(text)
        }
    }
}
