import Base
import Runtime
import KnowledgeBase
import Foundation

/// Decides the macOS notification as pure functions; `SystemNotifier` in CanvasMac only translates,
/// since `UNUserNotificationCenter` cannot run in a test target. Text goes through `SpokenText`: macOS can read it aloud.
public enum SystemNotification {

    public enum Category: String, Sendable, Equatable, CaseIterable {
        case permission
        case update
        /// A board needs the person: answers waiting or a result ready. Its one button is `showAction`.
        case board
    }

    /// While Canvas is frontmost.
    public enum Presentation: Sendable, Equatable {
        case alwaysShow
        /// Delivered silently to Notification Centre.
        case suppress
    }

    /// Questions and board needs always show, even when Canvas is frontmost: the person may be on another board.
    public static func presentationWhenActive(category: Category) -> Presentation {
        switch category {
        case .permission, .board: return .alwaysShow
        case .update: return .suppress
        }
    }

    /// Same three answers as the pane and the spoken hint. `rawValue` is the OS action identifier; keep it stable.
    public enum Action: String, Sendable, Equatable, CaseIterable {
        case allow
        case allowEdits
        case deny

        public var title: String {
            switch self {
            case .allow: return "Allow"
            case .allowEdits: return "Allow all edits"
            case .deny: return "Deny"
            }
        }
    }

    public struct Plan: Sendable, Equatable {
        /// Derived from the subject, so a repost replaces itself and an answered question can be withdrawn by name.
        public let identifier: String
        public let title: String
        public let body: String
        public let category: Category
        public let actions: [Action]
        /// An open ask's own buttons; a press answers the ask through its accept.
        public var askActions: [AskAction] = []
        /// A tapped button comes back as a bare string; the request id routes it.
        public let userInfo: [String: String]
        /// A finished or failed task's banner is silent.
        public var sound = true
    }

    /// The `.board` category's button: opens the board at what needs the person, as a click does.
    public static let showAction = (id: "show", title: "Show")

    public static let requestIDKey = "requestID"
    public static let sessionIDKey = "sessionID"
    public static let boardIDKey = "boardID"
    public static let askIDKey = "askID"

    /// Shared by posting and withdrawing, which see different values.
    public static func identifier(forRequestID requestID: String) -> String {
        "permission-\(requestID)"
    }

    /// Allow and Deny return through the permission handler, keyed by the consent id.
    public static func plan(consentID: String, asker: String, question: String, sessionID: String) -> Plan {
        Plan(
            identifier: identifier(forRequestID: consentID),
            title: SpokenText.forNotificationTitle("\(asker.isEmpty ? "Bicycle" : asker) needs an answer"),
            body: SpokenText.forNotificationBody(question),
            category: .permission,
            actions: [.allow, .deny],
            userInfo: [requestIDKey: consentID, sessionIDKey: sessionID]
        )
    }

    public static func plan(for pending: PermissionBroker.Pending) -> Plan {
        var actions: [Action] = [.allow]
        // Only when the CLI offered the grant.
        if pending.suggestion != nil { actions.append(.allowEdits) }
        actions.append(.deny)

        return Plan(
            identifier: identifier(forRequestID: pending.request.requestID),
            // Board in the title: a banner is read in about a second.
            title: SpokenText.forNotificationTitle("\(pending.source.boardName) needs an answer"),
            // Written question, not spoken: this surface has buttons.
            body: SpokenText.forNotificationBody(pending.writtenQuestion),
            category: .permission,
            actions: actions,
            userInfo: [
                requestIDKey: pending.request.requestID,
                sessionIDKey: pending.source.sessionID,
            ]
        )
    }

    public static func plan(for notification: SessionNotification) -> Plan? {
        let title: String
        let body: String
        switch notification.kind {
        case .completion:
            title = "\(notification.sessionLabel) result is ready"
            body = notification.detail ?? "The work you sent came back. Open Bicycle for what it did."
        case .error:
            title = "\(notification.sessionLabel) failed"
            body = notification.detail ?? "That work did not finish. Open Bicycle for why."
        case .notice, .question:
            title = notification.sessionLabel
            body = notification.detail ?? "Open Bicycle for the note."
        case .permission:
            // Already posted with buttons via `plan(for: Pending)`; a second banner would be buttonless.
            return nil
        }
        // A failure is not something to go and answer.
        let showsBoard = notification.boardID != nil && notification.kind != .error
        return Plan(
            identifier: "update-\(notification.id.uuidString)",
            title: SpokenText.forNotificationTitle(title),
            body: SpokenText.forNotificationBody(body),
            category: showsBoard ? .board : .update,
            actions: [],
            userInfo: notification.boardID.map { [boardIDKey: $0.uuidString] } ?? [:],
            sound: notification.kind != .completion && notification.kind != .error
        )
    }

    /// A spoken question left unanswered before a quit, shown again when its board opens. Show opens the board at it;
    /// the ask's own buttons answer it.
    public static func waitingQuestion(board: String, asked: String, ask: OpenAsk?, boardID: UUID, op: UUID) -> Plan {
        var info = [boardIDKey: boardID.uuidString]
        info[askIDKey] = ask?.id.uuidString
        return Plan(
            identifier: waitingIdentifier(op: op),
            title: SpokenText.forNotificationTitle("\(board) is waiting on you"),
            body: SpokenText.forNotificationBody("Bicycle asked you “\(asked)” and is waiting."),
            category: .board,
            actions: [],
            askActions: ask?.actions ?? [],
            userInfo: info
        )
    }

    /// Shared by posting and withdrawing: the notice goes when its turn's wait closes.
    public static func waitingIdentifier(op: UUID) -> String { "waiting-\(op.uuidString)" }

    /// The words for a board's new builder questions, on a `.question` row or said aloud.
    public static func needsAnswers(board: String, count: Int) -> (title: String, body: String) {
        ("\(board) needs \(count) answer\(count == 1 ? "" : "s")",
         count == 1 ? "A question only you can answer is on the card." : "Questions only you can answer are on the card.")
    }
}
