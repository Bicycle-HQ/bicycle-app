import Foundation
import Base

// `Decide.plan(.event)` decides what an event becomes; this says it, records it and hands on its decision through a `NoticeOutlet`.

public protocol NoticeOutlet: Sendable {
    /// Never called for `showOnly`; returns once the line is queued, so the next notice queues behind it.
    func speak(_ text: String, urgency: Urgency, event: Decide.Event) async
    /// Also into the conversation's history, so the next turn knows it.
    func record(_ text: String, urgency: Urgency, event: Decide.Event) async
    func decide(question: String, options: [String], task: UUID?) async
    /// Returns `false` when no voice conversation is live; the runner then says the plan's fixed line.
    func respond(_ frame: EventVoiceFrame, urgency: Urgency, event: Decide.Event) async -> Bool
    func stage(_ plan: Decide.TurnPlan, event: Decide.Event) async
}

extension NoticeOutlet {
    public func stage(_ plan: Decide.TurnPlan, event: Decide.Event) async {}
}

/// Notices are said one each, in arrival order, never merged.
public final class EventPlanRunner: EventSink, @unchecked Sendable {
    private let continuation: AsyncStream<Decide.Event>.Continuation
    private let worker: Task<Void, Never>
    private let holds: Held

    /// Automatic alerts wait while the person points with the laser; reports, edits and consents
    /// are never held.
    public var holdAlerts: (@Sendable () -> Bool)? {
        get { holds.lock.withLock { holds.hold } }
        set { holds.lock.withLock { holds.hold = newValue } }
    }

    private final class Held: @unchecked Sendable {
        let lock = NSLock()
        var hold: (@Sendable () -> Bool)?
        var events: [Decide.Event] = []
    }

    public typealias BoardForEvent = @Sendable (Decide.Event) async -> Decide.BoardState

    public init(outlet: any NoticeOutlet, channels: Decide.ChannelRegistry = .shipped,
                board: @escaping BoardForEvent = { _ in .empty }) {
        let (events, continuation) = AsyncStream<Decide.Event>.makeStream()
        self.continuation = continuation
        let holds = Held()
        self.holds = holds
        worker = Task {
            for await event in events {
                if event.noticeKind == .alert {
                    let held: Int? = holds.lock.withLock {
                        guard holds.hold?() == true else { return nil }
                        holds.events.append(event)
                        return holds.events.count
                    }
                    if let held {
                        Trace.line("event held kind=alert reason=laser held=\(held)")
                        continue
                    }
                }
                await Self.run(event, outlet: outlet, channels: channels, board: await board(event))
            }
        }
    }

    deinit {
        continuation.finish()
        worker.cancel()
    }

    public func receive(_ event: Decide.Event) {
        continuation.yield(event)
    }

    /// One still held when the laser points again is held again.
    public func releaseHeld() {
        let released = holds.lock.withLock {
            let events = holds.events
            holds.events = []
            return events
        }
        guard !released.isEmpty else { return }
        Trace.line("event released kind=alert count=\(released.count) reason=laser")
        for event in released { continuation.yield(event) }
    }

    public static func run(_ event: Decide.Event, outlet: any NoticeOutlet,
                           channels: Decide.ChannelRegistry = .shipped, board: Decide.BoardState = .empty) async {
        // No event plan reads the cut-offs.
        let plan = Decide.plan(.event(event), board, .shipped, channels: channels)
        Trace.line("event: \(event.noticeKind.rawValue) " + plan.traceLine)
        let task = event.task
        for piece in plan.pieces {
            switch piece.content {
            case let .line(text):
                let urgency = piece.urgency ?? .waitForPause
                await outlet.record(text, urgency: urgency, event: event)
                if urgency != .showOnly { await outlet.speak(text, urgency: urgency, event: event) }
            case let .decision(question, options):
                await outlet.decide(question: question, options: options, task: task)
            case .voice:
                let urgency = piece.urgency ?? .waitForPause
                guard !(await outlet.respond(EventVoiceFrame(plan: plan), urgency: urgency, event: event)) else {
                    continue
                }
                // With no voice model, show the highlight and say a fixed line.
                Trace.line("event: no voice model; fixed line instead of piece \(piece.id)")
                await outlet.stage(plan, event: event)
                guard let line = plan.eventFallbackLine else { continue }
                await outlet.record(line, urgency: urgency, event: event)
                if urgency != .showOnly { await outlet.speak(line, urgency: urgency, event: event) }
            case .island, .whiteboard, .steps:
                // No event plan carries these today.
                Trace.line("event: piece \(piece.id) not carried out (no handler)")
            }
        }
    }
}

extension Decide.Event {
    public var noticeKind: Decide.NoticeKind {
        switch self {
        case let .report(report, _): report.outcome == .failed ? .agentFailed : .agentFinished
        case .change: .edit
        case .alert, .pastedPullRequest, .pullRequestUpdated: .alert
        case .consent: .consent
        }
    }

    /// A consent's id, so an answer from another surface cuts the question.
    public var speechOwner: String? {
        if case let .consent(_, _, _, _, id) = self { return id }
        return nil
    }

    public var task: UUID? {
        switch self {
        case let .report(report, _): report.task
        case let .consent(task, _, _, _, _): task
        case .change, .alert, .pastedPullRequest, .pullRequestUpdated: nil
        }
    }
}
