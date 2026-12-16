import Base
import Runtime
import KnowledgeBase
import Foundation
import Observation

/// Everything dispatched is shown in activity.
/// Stores only dispatched briefs; look-ups are merged in from `LookupCoordinator.runs` at read time.
@MainActor
@Observable
public final class ActivityLedger {

    public static let maxDispatches = 200

    public struct DispatchRun: Identifiable, Sendable, Equatable {
        public var id: String { token }
        public let token: String
        public let sessionID: String
        public let brief: String
        public let dispatchedAt: Date
        public var finishedAt: Date?

        public init(token: String, sessionID: String, brief: String,
                    dispatchedAt: Date, finishedAt: Date? = nil) {
            self.token = token
            self.sessionID = sessionID
            self.brief = brief
            self.dispatchedAt = dispatchedAt
            self.finishedAt = finishedAt
        }
    }

    public private(set) var dispatches: [DispatchRun] = []

    /// Kept so a `showOnly` notice, which is not spoken, is still seen.
    public struct Notice: Identifiable, Sendable, Equatable {
        public let id: UUID
        public let sessionID: String
        public let text: String
        public let urgency: Urgency
        public let at: Date
        public let task: UUID?

        public init(id: UUID = UUID(), sessionID: String, text: String, urgency: Urgency, at: Date,
                    task: UUID? = nil) {
            self.id = id
            self.sessionID = sessionID
            self.text = text
            self.urgency = urgency
            self.at = at
            self.task = task
        }
    }

    public private(set) var notices: [Notice] = []

    public init() {}

    // MARK: - Recording

    /// Idempotent per token, so a rehydrated dispatch also seen live is not recorded twice.
    public func record(sessionID: String, token: String, brief: String, at date: Date = Date()) {
        guard !token.isEmpty, !sessionID.isEmpty else { return }
        guard !dispatches.contains(where: { $0.token == token }) else { return }
        dispatches.append(DispatchRun(token: token, sessionID: sessionID,
                                      brief: brief, dispatchedAt: date))
        if dispatches.count > Self.maxDispatches {
            dispatches.removeFirst(dispatches.count - Self.maxDispatches)
        }
    }

    public func recordNotice(sessionID: String, text: String, urgency: Urgency, task: UUID? = nil,
                             at date: Date = Date()) {
        guard !sessionID.isEmpty,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        notices.append(Notice(sessionID: sessionID, text: text, urgency: urgency, at: date, task: task))
        if notices.count > Self.maxDispatches {
            notices.removeFirst(notices.count - Self.maxDispatches)
        }
    }

    /// The entry stays. A closed token keeps its first `finishedAt`; four paths can close one dispatch.
    public func close(token: String, at date: Date = Date()) {
        guard let index = dispatches.firstIndex(where: { $0.token == token }),
              dispatches[index].finishedAt == nil
        else { return }
        dispatches[index].finishedAt = date
    }

    public func forget(sessionID: String) {
        dispatches.removeAll { $0.sessionID == sessionID }
        notices.removeAll { $0.sessionID == sessionID }
    }

    public func dispatches(inSession sessionID: String) -> [DispatchRun] {
        dispatches.filter { $0.sessionID == sessionID }
    }

    // MARK: - Reading

    /// Newest first; ties break on id so rows do not swap places on redraw.
    public func entries(inSession sessionID: String,
                        lookups: [WorkRun]) -> [ActivityEntry] {
        let merged = lookups.map(ActivityEntry.lookup)
            + dispatches(inSession: sessionID).map(ActivityEntry.dispatch)
            + notices.filter { $0.sessionID == sessionID }.map(ActivityEntry.notice)
        return merged.sorted { left, right in
            if left.startedAt != right.startedAt { return left.startedAt > right.startedAt }
            return left.id > right.id
        }
    }
}

public enum ActivityEntry: Identifiable, Sendable, Equatable {
    case lookup(WorkRun)
    case dispatch(ActivityLedger.DispatchRun)
    case notice(ActivityLedger.Notice)

    public var id: String {
        switch self {
        case let .lookup(run): "lookup-" + run.id.uuidString.lowercased()
        case let .dispatch(run): "dispatch-" + run.token
        case let .notice(notice): "notice-" + notice.id.uuidString.lowercased()
        }
    }

    public var brief: String {
        switch self {
        case let .lookup(run): run.brief
        case let .dispatch(run): run.brief
        case let .notice(notice): notice.text
        }
    }

    public var startedAt: Date {
        switch self {
        case let .lookup(run): run.startedAt
        case let .dispatch(run): run.dispatchedAt
        case let .notice(notice): notice.at
        }
    }

    public var finishedAt: Date? {
        switch self {
        case let .lookup(run): run.finishedAt
        case let .dispatch(run): run.finishedAt
        case let .notice(notice): notice.at
        }
    }

    public var isRunning: Bool {
        switch self {
        case let .lookup(run): !run.state.isTerminal
        case let .dispatch(run): run.finishedAt == nil
        case .notice: false
        }
    }

    /// Naming the island does not mean it still exists; the view checks the board first.
    public var islandID: String? {
        switch self {
        case let .lookup(run): WorkRun.workingIslandID(for: run)
        case .dispatch, .notice: nil
        }
    }
}
