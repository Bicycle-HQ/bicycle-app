import Base
import Runtime
import KnowledgeBase
import Foundation
import Observation

/// Read by two surfaces: a transient banner and the persistent list in `NotificationStore`.
public struct SessionNotification: Identifiable, Sendable, Equatable, Codable {
    public enum Kind: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
        case completion
        case error
        /// An agent blocked on an answer; it can be closed from other surfaces while its banner shows.
        case permission
        /// Not a failure: the run keeps going.
        case notice
        /// Questions wait on the board's card; the row has no buttons.
        case question
    }

    public let id: UUID
    public let sessionLabel: String
    public let kind: Kind
    /// What happened; `sessionLabel` says which thing. `nil` when there is nothing specific to say.
    public let detail: String?
    public let at: Date
    /// `.permission` only. `dismiss(matching:)` keys on it so a question answered elsewhere drops its banner.
    public let permissionRequestID: String?
    /// `nil` lands under "Unassigned".
    public let boardID: UUID?
    /// The sidebar reads look-up runs from `LookupCoordinator.runs`, so it skips these.
    public var runID: UUID?
    /// Pressing one calls `NotificationStore.onAction` with the row's `permissionRequestID`.
    public struct Action: Codable, Sendable, Equatable, Hashable {
        public let title: String
        public let value: String

        public init(title: String, value: String) {
            self.title = title
            self.value = value
        }

        public static let allow = Action(title: "Allow", value: "allow")
        public static let deny = Action(title: "Deny", value: "deny")
        public static let run = Action(title: "Run", value: "run")
        public static let notNow = Action(title: "Not now", value: "not-now")
    }

    /// Emptied when the question is settled.
    public internal(set) var actions: [Action]
    /// Only an explicit dismiss sets this; a banner fading never does.
    public internal(set) var dismissed: Bool

    public init(id: UUID = UUID(), sessionLabel: String, kind: Kind, detail: String? = nil,
                at: Date = Date(), permissionRequestID: String? = nil, actions: [Action] = [],
                dismissed: Bool = false, boardID: UUID? = nil, runID: UUID? = nil) {
        self.id = id
        self.boardID = boardID
        self.runID = runID
        self.actions = actions
        self.sessionLabel = sessionLabel
        self.kind = kind
        self.detail = detail
        self.at = at
        self.permissionRequestID = permissionRequestID
        self.dismissed = dismissed
    }
}

/// A banner fading never dismisses a record; only `dismiss(_:)` from a user action does,
/// so a missed banner is still in the list.
@MainActor
@Observable
public final class NotificationStore {

    /// Newest first by insertion; timestamps can tie.
    public private(set) var items: [SessionNotification] = []

    public var onPosted: ((SessionNotification) -> Void)?

    public var trace: ((String) -> Void)?

    public var onAction: ((String, SessionNotification.Action) -> Void)?

    /// A row posted with a handler closes on first press; the press does not reach `onAction`.
    @ObservationIgnored private var rowHandlers: [String: (SessionNotification.Action) -> Void] = [:]

    public init() {}

    // MARK: - Persistence

    @ObservationIgnored private var fileURL: URL?

    /// Drops records for deleted boards. Questions and notices are never saved.
    public func restore(from url: URL, boards: Set<UUID>) {
        fileURL = url
        if let data = try? Data(contentsOf: url),
           let saved = try? JSONDecoder().decode([SessionNotification].self, from: data) {
            let known = Set(items.map(\.id))
            let kept = saved.filter { record in
                record.boardID.map(boards.contains) ?? false && !known.contains(record.id)
            }
            items.append(contentsOf: kept)
        }
        persist()
    }

    private func persist() {
        guard let fileURL else { return }
        let saved = items.filter { !$0.dismissed && $0.boardID != nil && ($0.kind == .error || $0.kind == .completion) }
        guard let data = try? JSONEncoder().encode(saved) else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }

    public func perform(_ action: SessionNotification.Action, on id: SessionNotification.ID) {
        guard let row = items.first(where: { $0.id == id }), let key = row.permissionRequestID,
              row.actions.contains(action) else { return }
        trace?("notification action \(action.value) key=\(key)")
        if let handler = rowHandlers.removeValue(forKey: key) {
            dismiss(matching: key)
            handler(action)
            return
        }
        onAction?(key, action)
    }

    /// Buttons answer through `handler`, not `onAction`. `kind` is `.notice` for an actionable notice.
    @discardableResult
    public func ask(sessionLabel: String, detail: String, actions: [SessionNotification.Action],
                    kind: SessionNotification.Kind = .permission, boardID: UUID? = nil,
                    handler: @escaping (SessionNotification.Action) -> Void) -> SessionNotification {
        let key = "question-\(UUID().uuidString.lowercased())"
        rowHandlers[key] = handler
        return post(sessionLabel: sessionLabel, kind: kind, detail: detail,
                    permissionRequestID: key, actions: actions, boardID: boardID)
    }

    @discardableResult
    public func post(sessionLabel: String, kind: SessionNotification.Kind, detail: String? = nil,
                     at: Date = Date(),
                     permissionRequestID: String? = nil,
                     actions: [SessionNotification.Action] = [],
                     boardID: UUID? = nil, runID: UUID? = nil) -> SessionNotification {
        let notification = SessionNotification(sessionLabel: sessionLabel, kind: kind, detail: detail,
                                               at: at, permissionRequestID: permissionRequestID,
                                               actions: actions, boardID: boardID, runID: runID)
        items.insert(notification, at: 0)
        trace?("notification posted kind=\(kind.rawValue) label=\(sessionLabel)")
        onPosted?(notification)
        persist()
        return notification
    }

    /// Answered elsewhere (voice, board, OS banner, timeout). Sets `dismissed`: an answered question is not unread.
    @discardableResult
    public func dismiss(matching permissionRequestID: String) -> [SessionNotification.ID] {
        var dismissedIDs: [SessionNotification.ID] = []
        for index in items.indices where items[index].permissionRequestID == permissionRequestID {
            items[index].actions = []
            guard !items[index].dismissed else { continue }
            items[index].dismissed = true
            dismissedIDs.append(items[index].id)
        }
        persist()
        return dismissedIDs
    }

    /// Keeps the item in `items`; it only stops counting as unread.
    public func dismiss(_ id: SessionNotification.ID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].dismissed = true
        persist()
    }

    /// Oldest first; `nil` means records no board owns.
    public func unresolved(for boardID: UUID?) -> [SessionNotification] {
        items.reversed().filter { !$0.dismissed && $0.boardID == boardID }
    }

    /// Questions stay until answered; results and failures until their board card is shown or closed.
    public func resolve(boardID: UUID) {
        for index in items.indices where items[index].boardID == boardID && !items[index].dismissed
            && ![.permission, .completion, .error].contains(items[index].kind) {
            items[index].dismissed = true
        }
        persist()
    }

    public func resolveAll(boardID: UUID) {
        for index in items.indices where items[index].boardID == boardID {
            items[index].actions = []
            items[index].dismissed = true
        }
        persist()
    }

    public var unreadCount: Int {
        items.reduce(0) { $1.dismissed ? $0 : $0 + 1 }
    }
}
