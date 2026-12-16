import AppKit
import Work
import UserNotifications

/// Every word, button and routing key is decided by tested `CanvasCore.SystemNotification`; this only translates, since `UNUserNotificationCenter` is unreachable from tests.
@MainActor
final class SystemNotifier: NSObject, UNUserNotificationCenterDelegate {

    var onPermissionAction: ((String, SystemNotification.Action) -> Void)?

    /// An open ask's button: ask id, action id, board id.
    var onAskAction: ((UUID, String, UUID) -> Void)?

    /// The body was clicked. Carries the session id from `userInfo`.
    var onOpen: ((String) -> Void)?

    var trace: ((String) -> Void)?

    /// Two identifiers because a category's actions are fixed at registration.
    private static let permissionCategory = "canvas.permission"
    private static let permissionWithEditsCategory = "canvas.permission.edits"
    private static let updateCategory = "canvas.update"
    private static let boardCategory = "canvas.board"
    /// One category per ask: its buttons are the ask's own actions.
    nonisolated private static let askCategoryPrefix = "canvas.ask."

    /// `UNUserNotificationCenter.current()` raises (not nil) in a bare `swift run` executable, hence a guard.
    private var isAvailable: Bool { Bundle.main.bundleIdentifier != nil }

    private var authorized = false

    /// Does not ask: `PermissionAsks` asks after the first background dispatch.
    func start(onDenied: @escaping (String) -> Void) {
        guard isAvailable else {
            trace?("system notifications unavailable — this process has no bundle identifier")
            onDenied("Bicycle is not running from an app bundle, so macOS notifications are off. "
                   + "Build with scripts/bundle.sh to get them.")
            return
        }

        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.setNotificationCategories([
            Self.category(Self.permissionCategory, [.allow, .deny]),
            Self.category(Self.permissionWithEditsCategory, [.allow, .allowEdits, .deny]),
            UNNotificationCategory(identifier: Self.updateCategory, actions: [],
                                   intentIdentifiers: [], options: []),
            UNNotificationCategory(
                identifier: Self.boardCategory,
                actions: [UNNotificationAction(identifier: SystemNotification.showAction.id,
                                               title: SystemNotification.showAction.title, options: [.foreground])],
                intentIdentifiers: [], options: []),
        ])

        // Must be `@Sendable`: the OS calls it on its own queue and a main-actor closure traps in its prologue.
        nonisolated(unsafe) let denied = onDenied
        center.getNotificationSettings { @Sendable [weak self] settings in
            let status = settings.authorizationStatus
            Task { @MainActor in
                guard let self else { return }
                self.authorized = status == .authorized || status == .provisional
                if self.authorized {
                    self.trace?("system notifications authorized")
                    return
                }
                guard status == .denied else {
                    self.trace?("system notifications not asked yet")
                    return
                }
                // Logged so a long-forgotten denial explains the missing banners.
                self.trace?("system notifications NOT authorized: denied")
                denied("macOS notifications are off for Bicycle, so a question from an "
                       + "agent will only appear in Bicycle itself. Turn them on in System Settings › "
                       + "Notifications › Bicycle.")
            }
        }
    }

    func refreshAuthorization() {
        guard isAvailable else { return }
        UNUserNotificationCenter.current().getNotificationSettings { @Sendable [weak self] settings in
            let status = settings.authorizationStatus
            Task { @MainActor in
                guard let self else { return }
                let now = status == .authorized || status == .provisional
                if now != self.authorized { self.trace?("system notifications authorized=\(now)") }
                self.authorized = now
            }
        }
    }

    private static func category(_ identifier: String,
                                 _ actions: [SystemNotification.Action]) -> UNNotificationCategory {
        UNNotificationCategory(
            identifier: identifier,
            actions: actions.map {
                UNNotificationAction(identifier: $0.rawValue, title: $0.title, options: [])
            },
            intentIdentifiers: [],
            options: []
        )
    }

    func post(_ plan: SystemNotification.Plan) {
        guard isAvailable, authorized else { return }
        guard !plan.askActions.isEmpty, let askID = plan.userInfo[SystemNotification.askIDKey] else {
            return deliver(plan, category: Self.categoryIdentifier(for: plan))
        }
        // A category's buttons are fixed at registration, so the ask's category is added before the banner.
        let identifier = Self.askCategoryPrefix + askID
        let actions = plan.askActions.map {
            UNNotificationAction(identifier: $0.id, title: $0.label, options: [.foreground])
        } + [UNNotificationAction(identifier: SystemNotification.showAction.id,
                                  title: SystemNotification.showAction.title, options: [.foreground])]
        nonisolated(unsafe) let category = UNNotificationCategory(identifier: identifier, actions: actions,
                                                                  intentIdentifiers: [], options: [])
        UNUserNotificationCenter.current().getNotificationCategories { @Sendable [weak self] existing in
            let kept = existing.filter { $0.identifier != identifier }
            UNUserNotificationCenter.current().setNotificationCategories(kept.union([category]))
            Task { @MainActor in self?.deliver(plan, category: identifier) }
        }
    }

    private func deliver(_ plan: SystemNotification.Plan, category: String) {
        let content = UNMutableNotificationContent()
        content.title = plan.title
        content.body = plan.body
        content.sound = plan.sound ? .default : nil
        content.categoryIdentifier = category
        content.userInfo = plan.userInfo

        // The plan's identifier, so re-posting replaces the banner rather than stacking.
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: plan.identifier, content: content, trigger: nil)
        ) { @Sendable [weak self] error in
            // Called on the OS's queue for every post; without @Sendable the first notification crashes.
            guard let error else { return }
            Task { @MainActor in self?.trace?("system notification failed: \(error.localizedDescription)") }
        }
        trace?("system notification posted \(plan.identifier)")
    }

    /// A banner still offering Allow for a closed question would silently do nothing.
    func withdraw(identifier: String) {
        guard isAvailable else { return }
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
    }

    private static func categoryIdentifier(for plan: SystemNotification.Plan) -> String {
        switch plan.category {
        case .update: return updateCategory
        case .board: return boardCategory
        case .permission:
            return plan.actions.contains(.allowEdits) ? permissionWithEditsCategory : permissionCategory
        }
    }

    // MARK: - UNUserNotificationCenterDelegate

    /// Questions show even while Canvas is frontmost: a missed question blocks an agent. The decision is `SystemNotification.presentationWhenActive`.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // Read the non-`Sendable` payload here so only plain values cross the hop.
        let category = Self.category(forIdentifier: notification.request.content.categoryIdentifier)
        // The OS's closure is non-`Sendable`; it is called exactly once, from here.
        nonisolated(unsafe) let complete = completionHandler
        Task { @MainActor [category] in
            let show: UNNotificationPresentationOptions = [.banner, .sound]
            guard NSApp.isActive else { return complete(show) }
            // Unknown categories count as questions: one banner too many beats a blocked agent nobody sees.
            let presentation = SystemNotification.presentationWhenActive(category: category ?? .permission)
            complete(presentation == .alwaysShow ? show : [])
        }
    }

    /// `nonisolated`: `willPresent` reads it before hopping to the main actor.
    nonisolated private static func category(
        forIdentifier identifier: String
    ) -> SystemNotification.Category? {
        switch identifier {
        case permissionCategory, permissionWithEditsCategory: return .permission
        case updateCategory: return .update
        case boardCategory: return .board
        case _ where identifier.hasPrefix(askCategoryPrefix): return .board
        default: return nil
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        // Read the non-`Sendable` payload here so only strings cross the hop.
        let info = response.notification.request.content.userInfo
        let requestID = (info[SystemNotification.requestIDKey] as? String) ?? ""
        let sessionID = (info[SystemNotification.sessionIDKey] as? String)
            ?? (info[SystemNotification.boardIDKey] as? String) ?? ""
        let actionID = response.actionIdentifier
        let askID = (info[SystemNotification.askIDKey] as? String).flatMap(UUID.init(uuidString:))
        let boardID = (info[SystemNotification.boardIDKey] as? String).flatMap(UUID.init(uuidString:))
        nonisolated(unsafe) let complete = completionHandler

        Task { @MainActor [requestID, sessionID, actionID, askID, boardID] in
            defer { complete() }
            if !requestID.isEmpty, let action = SystemNotification.Action(rawValue: actionID) {
                self.trace?("system notification action \(actionID) request=\(requestID)")
                self.onPermissionAction?(requestID, action)
                return
            }
            if let askID, let boardID, actionID != UNNotificationDefaultActionIdentifier,
               actionID != UNNotificationDismissActionIdentifier, actionID != SystemNotification.showAction.id {
                self.trace?("system notification ask action \(actionID) ask=\(askID.uuidString.prefix(8))")
                self.onAskAction?(askID, actionID, boardID)
                return
            }
            // Only a click or Show brings Canvas forward; a dismissal must not.
            guard actionID == UNNotificationDefaultActionIdentifier
                    || actionID == SystemNotification.showAction.id else { return }
            NSApp.activate(ignoringOtherApps: true)
            if !sessionID.isEmpty { self.onOpen?(sessionID) }
        }
    }
}
