import Foundation

public struct AgentBrief: Codable, Equatable, Sendable {
    /// The composed brief, not the person's words (`WorkRun.brief` keeps those).
    public var text: String
    /// Its answer lands there.
    public var boardID: UUID?
    /// `nil` runs with no project.
    public var source: SourceID?
    /// `nil` lets the runner pick.
    public var harness: HarnessID?
    public var model: String?
    public var reasoningEffort: ReasoningEffort

    public init(text: String, boardID: UUID? = nil, source: SourceID? = nil, harness: HarnessID? = nil,
                model: String? = nil, reasoningEffort: ReasoningEffort = .modelDefault) {
        self.text = text
        self.boardID = boardID
        self.source = source
        self.harness = harness
        self.model = model
        self.reasoningEffort = reasoningEffort
    }
}

/// Index of an event from 0. Passing the last seen to `events(_:after:)` resumes with no loss or repeat.
public struct RunCursor: RawRepresentable, Hashable, Comparable, Codable, Sendable {
    public var rawValue: Int

    public init(rawValue: Int) { self.rawValue = rawValue }
    public init(_ rawValue: Int) { self.rawValue = rawValue }

    public static func < (lhs: RunCursor, rhs: RunCursor) -> Bool { lhs.rawValue < rhs.rawValue }

    // A bare JSON number on the wire.
    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(Int.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public struct RunEventRecord: Codable, Equatable, Sendable {
    public var cursor: RunCursor
    public var event: RunEvent

    public init(cursor: RunCursor, event: RunEvent) {
        self.cursor = cursor
        self.event = event
    }
}

/// Starts background agent runs and streams their `RunEvent`s. Ids are `WorkRun.id`. Board-wide views stay with `RunsReading`.
public protocol AgentRunner: Sendable {
    /// Returns once queued or spawned.
    func start(_ brief: AgentBrief) async throws -> UUID

    /// `after: nil` replays from the start. Finishes after a terminal event; throws for an unknown run or lost connection.
    func events(_ id: UUID, after cursor: RunCursor?) -> AsyncThrowingStream<RunEventRecord, Error>

    /// The stream ends with `cancelled`. An ended run is left as is.
    func cancel(_ id: UUID) async
}

/// A host whose boards already own background runs (the Mac): the board builds the brief, launches the run and keeps its state.
public protocol BoardRunHost: Sendable {
    /// The turn's dispatch step on `boardID`; it takes the confirmed `DispatchFrame` and hands it to the board.
    @MainActor func dispatchStage(boardID: UUID, lane: TurnLane, history: any ConversationHistoryReading) -> (any FrameProcessor)?
    /// Every run's transitions.
    @MainActor var runEvents: any RunEvents { get }
    /// The host's own setting.
    var confirmationPolicy: DispatchPolicy { get }
    /// The board's runs as a turn reads them; called off the main actor. `nil` on a quiet board.
    func inFlightSummary(boardID: UUID) -> String?
}
