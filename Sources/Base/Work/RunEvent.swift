import Foundation

/// One moment in a background run's life, as its coordinator reports it.
public enum RunEvent: Sendable, Equatable {
    /// Journalled and queued or spawned.
    case started(WorkRun)
    /// After the event was appended to the run's `events`.
    case agent(WorkRun, AgentStreamEvent)
    case answered(WorkRun, LookupAnswer)
    /// The reason is already a sentence for the ear.
    case failed(WorkRun, String)
    case cancelled(WorkRun)
}

@MainActor
public protocol RunEventObserver: AnyObject {
    func runEvent(_ event: RunEvent)
}

@MainActor
public protocol RunEvents: AnyObject {
    /// Called synchronously in registration order; held weakly.
    func addObserver(_ observer: any RunEventObserver)
}

// MARK: - Wire coding
// Enums with associated values are written as `{"case": ..., fields}` because TypeScript mirrors them.

extension RunEvent: Codable {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: WireKey.self)
        let run: WorkRun = try c.req("run")
        switch try c.req("case", as: String.self) {
        case "started": self = .started(run)
        case "agent": self = .agent(run, try c.req("event"))
        case "answered": self = .answered(run, try c.req("answer"))
        case "failed": self = .failed(run, try c.req("reason"))
        case "cancelled": self = .cancelled(run)
        case let other:
            throw DecodingError.dataCorruptedError(forKey: "case", in: c, debugDescription: "unknown run event \(other)")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: WireKey.self)
        switch self {
        case let .started(run):
            try c.put("started", "case"); try c.put(run, "run")
        case let .agent(run, event):
            try c.put("agent", "case"); try c.put(run, "run"); try c.put(event, "event")
        case let .answered(run, answer):
            try c.put("answered", "case"); try c.put(run, "run"); try c.put(answer, "answer")
        case let .failed(run, reason):
            try c.put("failed", "case"); try c.put(run, "run"); try c.put(reason, "reason")
        case let .cancelled(run):
            try c.put("cancelled", "case"); try c.put(run, "run")
        }
    }
}

extension WorkRun.State: Codable {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: WireKey.self)
        switch try c.req("case", as: String.self) {
        case "queued": self = .queued
        case "running": self = .running
        case "answered": self = .answered(try c.req("answer"))
        case "failed": self = .failed(try c.req("reason"))
        case "cancelled": self = .cancelled
        case let other:
            throw DecodingError.dataCorruptedError(forKey: "case", in: c, debugDescription: "unknown run state \(other)")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: WireKey.self)
        switch self {
        case .queued: try c.put("queued", "case")
        case .running: try c.put("running", "case")
        case let .answered(answer): try c.put("answered", "case"); try c.put(answer, "answer")
        case let .failed(reason): try c.put("failed", "case"); try c.put(reason, "reason")
        case .cancelled: try c.put("cancelled", "case")
        }
    }
}

extension ConversationScope: Codable {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: WireKey.self)
        switch try c.req("case", as: String.self) {
        case "board": self = .board(id: try c.req("id"), sessionID: try c.req("sessionID"))
        case "session": self = .session(id: try c.req("id"))
        case let other:
            throw DecodingError.dataCorruptedError(forKey: "case", in: c, debugDescription: "unknown scope \(other)")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: WireKey.self)
        switch self {
        case let .board(id, sessionID):
            try c.put("board", "case"); try c.put(id, "id"); try c.put(sessionID, "sessionID")
        case let .session(id):
            try c.put("session", "case"); try c.put(id, "id")
        }
    }
}

extension LookupDebrief.Figure: Codable {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: WireKey.self)
        switch try c.req("case", as: String.self) {
        case "sequence": self = .sequence(participants: try c.req("participants"), messages: try c.req("messages"))
        case "flow": self = .flow(nodes: try c.req("nodes"), edges: try c.req("edges"))
        case let other:
            throw DecodingError.dataCorruptedError(forKey: "case", in: c, debugDescription: "unknown figure \(other)")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: WireKey.self)
        switch self {
        case let .sequence(participants, messages):
            try c.put("sequence", "case"); try c.put(participants, "participants"); try c.put(messages, "messages")
        case let .flow(nodes, edges):
            try c.put("flow", "case"); try c.put(nodes, "nodes"); try c.put(edges, "edges")
        }
    }
}

extension Effect: Codable {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: WireKey.self)
        switch try c.req("case", as: String.self) {
        case "send": self = .send
        case "pay": self = .pay
        case "delete": self = .delete
        case "publish": self = .publish
        case "other": self = .other(try c.req("text"))
        case let other:
            throw DecodingError.dataCorruptedError(forKey: "case", in: c, debugDescription: "unknown effect \(other)")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: WireKey.self)
        switch self {
        case .send: try c.put("send", "case")
        case .pay: try c.put("pay", "case")
        case .delete: try c.put("delete", "case")
        case .publish: try c.put("publish", "case")
        case let .other(text): try c.put("other", "case"); try c.put(text, "text")
        }
    }
}
