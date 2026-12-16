import Foundation

public struct TelemetryAttribute: Sendable, Equatable {
    public enum Value: Sendable, Equatable {
        case string(String)
        case int(Int)
        case bool(Bool)
        case double(Double)
    }

    public let key: String
    public let value: Value

    public init(_ key: String, _ value: Value) {
        self.key = key
        self.value = value
    }
}

/// Mirrors the `end=` values `TurnTiming` writes.
public enum TurnEnd: String, Sendable, Equatable, CaseIterable {
    case audio
    case replyEnd = "reply_end"
    case interrupted
    case superseded
    case noFinal = "no_final"
}

public enum ErrorKind: String, Sendable, Equatable, CaseIterable {
    case asr, tts, llm, vad, audio, network, auth, model, storage, other
}

public enum ModelKind: String, Sendable, Equatable, CaseIterable {
    case asr, tts, vad
    case smartTurn = "smart_turn"
    case voiceLLM = "voice_llm"
    case authoringLLM = "authoring_llm"
    case embedding
    case echoCanceller = "echo_canceller"
    case voiceIsolation = "voice_isolation"
}

public enum Backend: String, Sendable, Equatable, CaseIterable {
    case onDevice = "on_device"
    case cloud
    case system
}

/// Anything not matching `^[a-z0-9_.]{1,64}$` becomes `"invalid"`, so free text cannot leave the Mac.
public struct ErrorCode: Sendable, Equatable, Hashable {
    public static let invalid = "invalid"

    public let rawValue: String

    public init(_ raw: String) {
        rawValue = Self.isValid(raw) ? raw : Self.invalid
    }

    public static func isValid(_ raw: String) -> Bool {
        let scalars = raw.unicodeScalars
        guard (1...64).contains(scalars.count) else { return false }
        return scalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "_" || $0 == "." }
    }
}

/// Carries no names or paths: the repository is a salted hash; a non-hex `repoHash` is discarded.
public struct TurnSample: Sendable, Equatable {
    public var turnId: UUID?
    public var silenceMs: Int?
    public var stopToFinalMs: Int?
    public var finalToTokenMs: Int?
    public var tokenToAudioMs: Int?
    public var stopToAudioMs: Int?
    public var bargeInStopMs: Int?
    public var end: TurnEnd
    public var boardId: UUID?
    public private(set) var repoHash: String?
    public var extra: [TelemetryAttribute] = []

    public init(
        turnId: UUID?,
        silenceMs: Int? = nil,
        stopToFinalMs: Int? = nil,
        finalToTokenMs: Int? = nil,
        tokenToAudioMs: Int? = nil,
        stopToAudioMs: Int? = nil,
        bargeInStopMs: Int? = nil,
        end: TurnEnd,
        boardId: UUID? = nil,
        repoHash: String? = nil
    ) {
        self.turnId = turnId
        self.silenceMs = silenceMs
        self.stopToFinalMs = stopToFinalMs
        self.finalToTokenMs = finalToTokenMs
        self.tokenToAudioMs = tokenToAudioMs
        self.stopToAudioMs = stopToAudioMs
        self.bargeInStopMs = bargeInStopMs
        self.end = end
        self.boardId = boardId
        self.repoHash = repoHash.flatMap { hash in
            (1...64).contains(hash.count) && hash.allSatisfy { $0.isHexDigit && !$0.isUppercase } ? hash : nil
        }
    }
}

public struct SpanSample: Sendable, Equatable {
    public var traceId: String
    public var spanId: String
    public var parentId: String?
    public var name: String
    public var start: Date
    public var end: Date
    public var attributes: [TelemetryAttribute]
    public var error: String?
    public var events: [SpanEventSample]
    public var links: [SpanLinkSample]

    public init(traceId: String, spanId: String, parentId: String?, name: String, start: Date, end: Date,
                attributes: [TelemetryAttribute], error: String? = nil,
                events: [SpanEventSample] = [], links: [SpanLinkSample] = []) {
        self.traceId = traceId
        self.spanId = spanId
        self.parentId = parentId
        self.name = name
        self.start = start
        self.end = end
        self.attributes = attributes
        self.error = error
        self.events = events
        self.links = links
    }
}

public struct SpanEventSample: Sendable, Equatable {
    public var name: String
    public var time: Date
    public var attributes: [TelemetryAttribute]

    public init(name: String, time: Date, attributes: [TelemetryAttribute] = []) {
        self.name = name
        self.time = time
        self.attributes = attributes
    }
}

public struct SpanLinkSample: Sendable, Equatable {
    public var traceId: String
    public var spanId: String
    public var attributes: [TelemetryAttribute]

    public init(traceId: String, spanId: String, attributes: [TelemetryAttribute] = []) {
        self.traceId = traceId
        self.spanId = spanId
        self.attributes = attributes
    }
}

/// Only `span` may carry words, and only when the person lets prompts and replies be shared.
public enum TelemetryEvent: Sendable, Equatable {
    case turn(TurnSample)
    case span(SpanSample)
    case conversationStarted
    case conversationEnded(turns: Int)
    case error(kind: ErrorKind, code: ErrorCode)
    case modelLoaded(model: ModelKind, ms: Int)
    case fallback(model: ModelKind, from: Backend, to: Backend)
    case memoryHigh(thresholdMB: Int, footprintMB: Int, growthMBPerMinute: Int?)

    public var name: String {
        switch self {
        case .turn: "voice.turn"
        case let .span(sample): sample.name
        case .conversationStarted: "conversation.started"
        case .conversationEnded: "conversation.ended"
        case .error: "error"
        case .modelLoaded: "model.loaded"
        case .fallback: "fallback"
        case .memoryHigh: "memory.high"
        }
    }
}

public struct TelemetryRecord: Sendable, Equatable {
    public let event: TelemetryEvent
    public let time: Date

    public init(_ event: TelemetryEvent, at time: Date) {
        self.event = event
        self.time = time
    }
}
