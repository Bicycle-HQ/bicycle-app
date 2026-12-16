import Base
import Foundation

// The example writer's JSON is read as it streams; each complete step publishes a longer record, and the walk never plays ahead of the stream. The full parse stays the fallback.

/// Set around a writer call; models that do not stream never call it.
public enum ExampleStream {
    @TaskLocal public static var sink: (@Sendable (String) -> Void)?
}

/// Reports when each top-level value and each `steps` element is complete.
struct ExampleStreamScanner {
    enum Event: Equatable {
        /// `end` is the index just past the value.
        case part(String, end: Int)
        /// Element `number` (from 1) of `steps` is complete.
        case step(Int, end: Int)
    }

    private(set) var text: [Character] = []
    private(set) var start: Int?
    private var position = 0
    private var depth = 0
    private var inString = false
    private var escaped = false
    private var stringStart = 0
    private var lastString: String?
    private var key: String?
    private var expectingKey = true
    private var steps = 0
    private var done = false

    mutating func feed(_ chunk: String) -> [Event] {
        text.append(contentsOf: chunk)
        var events: [Event] = []
        while position < text.count, !done {
            let character = text[position]
            defer { position += 1 }
            if start == nil {
                if character == "{" { start = position; depth = 1; expectingKey = true }
                continue
            }
            if inString {
                if escaped { escaped = false } else if character == "\\" { escaped = true }
                else if character == "\"" {
                    inString = false
                    lastString = String(text[(stringStart + 1)..<position])
                }
                continue
            }
            switch character {
            case "\"":
                inString = true
                stringStart = position
            case ":":
                if depth == 1, expectingKey { key = lastString; expectingKey = false }
            case "{", "[":
                depth += 1
            case "}", "]":
                depth -= 1
                if depth == 2, character == "}", key == "steps" {
                    steps += 1
                    events.append(.step(steps, end: position + 1))
                }
                if depth == 0 {
                    if let key { events.append(.part(key, end: position)) }
                    done = true
                }
            case ",":
                if depth == 1 {
                    if let key { events.append(.part(key, end: position)) }
                    key = nil
                    expectingKey = true
                }
            default:
                break
            }
        }
        return events
    }

    /// The keys before `steps` and the steps so far, closed after `end`.
    func prefixObject(endingAt end: Int) -> [String: Any]? {
        guard let start, end <= text.count else { return nil }
        let prefix = String(text[start..<end]) + "]}"
        guard let data = prefix.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}

public final class ExampleGrowth: @unchecked Sendable {
    private let lock = Lock()
    private var latest: ExampleRecord?
    private var finished = false

    public init() {}

    public var state: (record: ExampleRecord?, finished: Bool) {
        lock.withLock { (latest, finished) }
    }

    func publish(_ record: ExampleRecord) {
        lock.withLock {
            guard !finished, record.steps.count >= (latest?.steps.count ?? 0) else { return }
            latest = record
        }
    }

    /// `nil` when the finished answer gave none; the walk ends on the steps it has.
    func finish(_ record: ExampleRecord?) {
        lock.withLock {
            if let record { latest = record }
            finished = true
        }
    }

    /// Waits (polling) for the first record or the writer's end.
    public func first() async -> ExampleRecord? {
        while true {
            let now = state
            if let record = now.record { return record }
            if now.finished || Task.isCancelled { return nil }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Waits for a record with more steps than `count`, or the end.
    public func next(after count: Int) async -> (record: ExampleRecord?, finished: Bool) {
        while true {
            let now = state
            if now.finished { return now }
            if let record = now.record, record.steps.count > count { return (record, false) }
            if Task.isCancelled { return (nil, true) }
            try? await Task.sleep(for: .milliseconds(80))
        }
    }
}

/// The walk's adopter polls it; `token` (the drawing's example namespace) tells one turn's walk from the next on the same drawing.
public final class WalkScriptGrowth: @unchecked Sendable {
    public static let shared = WalkScriptGrowth()

    public struct Entry: Sendable {
        public var token: String
        public var script: WalkScript
        public var finished: Bool
    }

    private let lock = Lock()
    private var entries: [String: Entry] = [:]

    public func begin(drawing: String, token: String, script: WalkScript) {
        lock.withLock { entries[drawing] = Entry(token: token, script: script, finished: false) }
    }

    public func update(drawing: String, token: String, script: WalkScript, finished: Bool) {
        lock.withLock {
            guard entries[drawing]?.token == token else { return }
            entries[drawing] = Entry(token: token, script: script, finished: finished)
        }
    }

    public func entry(drawing: String) -> Entry? {
        lock.withLock { entries[drawing] }
    }
}
