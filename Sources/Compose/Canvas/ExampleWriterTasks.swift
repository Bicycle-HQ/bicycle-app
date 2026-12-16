import Base
import RuntimeCore
import Foundation

// One example writer call per turn, keyed by operation id, shared by the whiteboard and island paths so no second writer runs.

/// What the example writer gave: the form lowered to its record, the writer's word that there is no
/// process to walk, or why no form could be read.
public enum ExampleOutcome: Sendable, Equatable {
    case record(ExampleRecord)
    case notAProcess(String)
    case failed(String)

    /// The form decides the surface; parties sending things to each other go on the island.
    public var isExchange: Bool {
        if case let .record(record) = self { return record.primitives?.isExchange == true }
        return false
    }

    public var traceName: String {
        switch self {
        case let .record(record): record.primitives?.isExchange == true ? "exchange" : "state"
        case .notAProcess: "not_a_process"
        case .failed: "failed"
        }
    }
}

/// The turn's one example writer task, by operation id.
public final class ExampleWriterTasks: @unchecked Sendable {
    public static let shared = ExampleWriterTasks()

    /// `nil` in a process with no app: the first consumer then starts its own task.
    public typealias Writer = @Sendable (PresentationRequest) async -> ExampleOutcome

    private let lock = Lock()
    private var tasks: [UUID: Task<ExampleOutcome, Never>] = [:]
    private var completed: Set<UUID> = []
    private var order: [UUID] = []
    private var writer: Writer?
    /// Older tasks are dropped, not cancelled.
    static let kept = 16

    public init() {}

    public func setWriter(_ writer: Writer?) {
        lock.withLock { self.writer = writer }
    }

    /// A host without one sends every teaching turn down a different path.
    public var hasWriter: Bool {
        lock.withLock { writer != nil }
    }

    public func existing(_ op: UUID?) -> Task<ExampleOutcome, Never>? {
        guard let op else { return nil }
        return lock.withLock { tasks[op] }
    }

    /// `false` when there is no writer or no operation id.
    @discardableResult
    public func start(_ request: PresentationRequest, from: String) -> Bool {
        guard let op = request.operationID, let writer = lock.withLock({ self.writer }) else { return false }
        _ = task(op: op, from: from) { await writer(request) }
        return true
    }

    /// Correctness over latency: starts the task at once, but the writer waits for the voice's opening scene from `feed`.
    @discardableResult
    public func start(_ request: PresentationRequest, from: String,
                      waitingFor feed: ExampleSceneFeed, until deadline: Date) -> Bool {
        guard let op = request.operationID, let writer = lock.withLock({ self.writer }) else { return false }
        _ = task(op: op, from: from) {
            let began = Date()
            let heard = await feed.wait(until: deadline)
            var request = request
            request.voiceScene = heard.text
            var line = "example writer waited for scene ms=\(Int(Date().timeIntervalSince(began) * 1_000))"
                + " chars=\(heard.text?.count ?? 0) fallback=\(heard.text == nil ? "yes" : "no")"
            if heard.text == nil { line += " reason=\(heard.reason)" } else { line += " whole=\(heard.whole ? "yes" : "no")" }
            Trace.line(line + " op=\(op.uuidString.prefix(8))")
            return await writer(request)
        }
        return true
    }

    /// With no operation id, `make` runs as a task of its own, not kept.
    public func task(op: UUID?, from: String,
                     make: @escaping @Sendable () async -> ExampleOutcome) -> Task<ExampleOutcome, Never> {
        guard let op else { return Task { await make() } }
        var created = false
        let found: Task<ExampleOutcome, Never> = lock.withLock {
            if let running = tasks[op] { return running }
            created = true
            let scope = TurnLedger.Scope(op: op, part: "example_writer")
            // Register before the task can emit started/done; a late queued mark would reopen the ledger part as example_writer#2.
            TurnLedger.mark(op, "example_writer", .queued, fields: ["from": from])
            let made = Task {
                let outcome = await TurnLedger.$scope.withValue(scope) { await make() }
                let result: ExampleOutcome = self.lock.withLock {
                    if self.tasks[op] != nil { self.completed.insert(op) }
                    // Some providers finish despite cancellation; consumers still get a cancelled outcome.
                    return Task.isCancelled ? .failed("cancelled") : outcome
                }
                switch result {
                case .record:
                    TurnLedger.mark(op, "example_writer", .done)
                case let .notAProcess(reason):
                    TurnLedger.mark(op, "example_writer", .done, reason: reason, fields: ["applies": "no"])
                case let .failed(reason):
                    TurnLedger.mark(op, "example_writer", Task.isCancelled ? .cancelled : .failed, reason: reason)
                }
                return result
            }
            tasks[op] = made
            order.append(op)
            while order.count > Self.kept {
                let old = order.removeFirst()
                tasks[old] = nil
                completed.remove(old)
            }
            return made
        }
        if created {
            Trace.line("example writer task started op=\(op.uuidString.prefix(8)) from=\(from)")
        } else {
            Trace.line("example writer task shared op=\(op.uuidString.prefix(8)) by=\(from)")
        }
        return found
    }

    private var growths: [UUID: ExampleGrowth] = [:]

    public func makeGrowth(_ op: UUID?) -> ExampleGrowth? {
        guard let op else { return nil }
        return lock.withLock {
            let growth = ExampleGrowth()
            growths[op] = growth
            if growths.count > Self.kept, let old = growths.keys.first(where: { tasks[$0] == nil && $0 != op }) {
                growths[old] = nil
            }
            return growth
        }
    }

    public func growth(_ op: UUID?) -> ExampleGrowth? {
        guard let op else { return nil }
        return lock.withLock { growths[op] }
    }

    /// The first streamed record, or the outcome when the writer ends before one streams.
    public func firstOutcome(_ op: UUID?) async -> ExampleOutcome? {
        guard let op, let task = existing(op) else { return nil }
        while true {
            if let record = growth(op)?.state.record, !Task.isCancelled { return .record(record) }
            if lock.withLock({ completed.contains(op) }) || Task.isCancelled { return await task.value }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// A consumer still waiting reads `.failed("cancelled")`.
    public func cancel(_ op: UUID?, reason: String) {
        guard let op else { return }
        let cancelled = lock.withLock {
            guard !completed.contains(op), let running = tasks[op], !running.isCancelled else { return false }
            // Serialized with completion, so a finished task cannot be relabelled cancelled by the next turn's barge-in.
            running.cancel()
            return true
        }
        guard cancelled else { return }
        TurnLedger.mark(op, "example_writer", .cancelled, reason: reason)
        Trace.line("example writer task cancelled op=\(op.uuidString.prefix(8)) reason=\(reason)")
    }
}

/// The voice reply as it streams; the writer waits for the whole opening so its example lives inside the scene the person heard.
public final class ExampleSceneFeed: @unchecked Sendable {
    /// Sentences the writer needs at least: the scene, then its tension.
    static let sentences = 2

    public struct Heard: Sendable {
        /// The voice's opening; nil when the writer starts without it.
        public var text: String?
        /// The whole reply (true) or the sentences complete at the timeout.
        public var whole: Bool
        /// Why the writer starts without it ("-" when it has it).
        public var reason: String
    }

    private let lock = Lock()
    private var text = ""
    private var finished = false
    private var failure: String?

    public init() {}

    public func add(_ piece: String) {
        lock.withLock { if !finished { text += piece } }
    }

    /// The voice reply ended; `failure` names why when it did not end well.
    public func finish(failure: String? = nil) {
        lock.withLock {
            guard !finished else { return }
            finished = true
            self.failure = failure
        }
    }

    /// Nil text with a reason when the reply failed, was empty, had fewer than two sentences, or the wait was cancelled.
    public func wait(until deadline: Date) async -> Heard {
        while true {
            let (said, finished, failure) = lock.withLock { (text, self.finished, self.failure) }
            let ends = Self.sentenceEnds(in: said + (finished ? " " : ""))
            if finished {
                if let failure { return Heard(text: nil, whole: false, reason: "voice_\(failure)") }
                let trimmed = said.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { return Heard(text: nil, whole: false, reason: "empty_reply") }
                if ends.count < Self.sentences { return Heard(text: nil, whole: false, reason: "under_two_sentences") }
                return Heard(text: trimmed, whole: true, reason: "-")
            }
            if Task.isCancelled { return Heard(text: nil, whole: false, reason: "cancelled") }
            if Date() >= deadline {
                guard ends.count >= Self.sentences, let last = ends.last else {
                    return Heard(text: nil, whole: false, reason: "timeout")
                }
                let part = String(said[..<last]).trimmingCharacters(in: .whitespacesAndNewlines)
                return Heard(text: part, whole: false, reason: "-")
            }
            try? await Task.sleep(for: .milliseconds(30))
        }
    }

    /// Positions just past each `.`, `!`, `?` or `…` that ends a sentence
    /// with a letter in it and is followed by whitespace.
    static func sentenceEnds(in text: String) -> [String.Index] {
        var ends: [String.Index] = []
        var start = text.startIndex
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(after: index)
            if ".!?…".contains(text[index]), next < text.endIndex, text[next].isWhitespace,
               text[start..<next].contains(where: \.isLetter) {
                ends.append(next)
                start = next
            }
            index = next
        }
        return ends
    }
}
