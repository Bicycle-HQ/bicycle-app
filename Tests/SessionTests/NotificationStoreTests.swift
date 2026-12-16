import Foundation
import Testing
@testable import Work

/// D5: one store, two surfaces. The banner (built in `CanvasMac`, untestable
/// here) auto-fades on its own timer and must never touch `dismissed` — only
/// an explicit dismiss does. These tests pin that distinction at the store
/// level, since it is the one place it CAN be pinned without a test target
/// for `CanvasMac`.
@MainActor
struct NotificationStoreTests {

    // MARK: - The whole point of D5

    /// A banner auto-fading is a display decision, not a data one: nothing
    /// about a notification's record changes just because a timer expired
    /// and a window went away. Modelled here as "time passes with no call to
    /// `dismiss` at all" — exactly what a banner's auto-fade looks like from
    /// the store's point of view, since the store exposes no fade API for a
    /// banner to call in the first place.
    ///
    /// An implementation that (wrongly) deleted the record on some implicit
    /// expiry would fail this by `items` coming back empty or missing the
    /// posted notification.
    @Test func autoFadeLeavesNotificationInListUndismissed() {
        let store = NotificationStore()
        let posted = store.post(sessionLabel: "scooter", kind: .completion)

        // Simulates the banner's timer firing and the window disappearing —
        // which, by construction, calls nothing on the store at all.

        #expect(store.items.count == 1)
        #expect(store.items.first?.id == posted.id)
        #expect(store.items.first?.dismissed == false)
        #expect(store.unreadCount == 1)
    }

    @Test func explicitDismissMarksTheRecordDismissed() {
        let store = NotificationStore()
        let posted = store.post(sessionLabel: "scooter", kind: .completion)

        store.dismiss(posted.id)

        // Still IN the list — dismiss never deletes, see the store's doc
        // comment: the list is a full history of what fired this launch.
        #expect(store.items.count == 1)
        #expect(store.items.first?.dismissed == true)
    }

    @Test func dismissingAnUnknownIDIsANoOp() {
        let store = NotificationStore()
        store.post(sessionLabel: "scooter", kind: .completion)

        store.dismiss(UUID())

        #expect(store.items.allSatisfy { !$0.dismissed })
    }

    // MARK: - Unread count

    @Test func unreadCountReflectsOnlyUndismissedNotifications() {
        let store = NotificationStore()
        let a = store.post(sessionLabel: "one", kind: .completion)
        store.post(sessionLabel: "two", kind: .error)
        let c = store.post(sessionLabel: "three", kind: .completion)

        #expect(store.unreadCount == 3)

        store.dismiss(a.id)
        #expect(store.unreadCount == 2)

        store.dismiss(c.id)
        #expect(store.unreadCount == 1)
    }

    @Test func unreadCountIsZeroWhenEmptyOrFullyDismissed() {
        let store = NotificationStore()
        #expect(store.unreadCount == 0)

        let posted = store.post(sessionLabel: "one", kind: .completion)
        store.dismiss(posted.id)
        #expect(store.unreadCount == 0)
    }

    // MARK: - Ordering

    @Test func orderingIsNewestFirst() {
        let store = NotificationStore()
        let first = store.post(sessionLabel: "first", kind: .completion, at: Date(timeIntervalSince1970: 1))
        let second = store.post(sessionLabel: "second", kind: .completion, at: Date(timeIntervalSince1970: 2))
        let third = store.post(sessionLabel: "third", kind: .completion, at: Date(timeIntervalSince1970: 3))

        #expect(store.items.map(\.id) == [third.id, second.id, first.id])
    }

    /// Ordering is by insertion, not by re-sorting on `at` — two posts can
    /// legitimately share a timestamp, and insertion order is the only
    /// unambiguous "newest" in that case.
    @Test func orderingIsStableForEqualTimestamps() {
        let store = NotificationStore()
        let sameInstant = Date(timeIntervalSince1970: 1000)
        let first = store.post(sessionLabel: "first", kind: .completion, at: sameInstant)
        let second = store.post(sessionLabel: "second", kind: .completion, at: sameInstant)

        #expect(store.items.map(\.id) == [second.id, first.id])
    }

    // MARK: - onPosted seam

    @Test func onPostedFiresSynchronouslyWithTheNewNotification() {
        let store = NotificationStore()
        var seen: [SessionNotification] = []
        store.onPosted = { seen.append($0) }

        let posted = store.post(sessionLabel: "scooter", kind: .error)

        #expect(seen.map(\.id) == [posted.id])
    }

    // MARK: - A question, in the app as well as in the corner (2026-08-31)

    /// The written question, not the spoken one: this record drives a banner
    /// you look at, and the spoken form ends "say yes allow it" — an
    /// instruction to do the wrong thing on a surface you answer by clicking.
    @Test func aQuestionCarriesItsWrittenFormAndItsRequestID() {
        let store = NotificationStore()
        let written = "The agent on canvas-mac wants to write app.py — allow?"

        let posted = store.post(sessionLabel: "canvas-mac", kind: .permission,
                                detail: written, permissionRequestID: "req-1")

        #expect(posted.kind == .permission)
        #expect(posted.permissionRequestID == "req-1")
        #expect(store.items.first?.detail == written)
    }

    /// Answered by voice, on the board, by the OS banner's own Allow button,
    /// or expired — the in-app banner has to go with it, exactly as the OS
    /// one is withdrawn. A banner still showing a question that is closed is
    /// a question the person will try to answer twice.
    @Test func answeringElsewhereDismissesThatQuestionAndNoOther() {
        let store = NotificationStore()
        let question = store.post(sessionLabel: "a", kind: .permission, permissionRequestID: "req-1")
        let other = store.post(sessionLabel: "b", kind: .permission, permissionRequestID: "req-2")

        let dismissed = store.dismiss(matching: "req-1")

        #expect(dismissed == [question.id])
        #expect(store.items.first(where: { $0.id == question.id })?.dismissed == true)
        #expect(store.items.first(where: { $0.id == other.id })?.dismissed == false)
        #expect(store.unreadCount == 1)
    }

    @Test func dismissingByAnUnknownRequestIDIsANoOp() {
        let store = NotificationStore()
        store.post(sessionLabel: "a", kind: .completion)

        #expect(store.dismiss(matching: "req-1").isEmpty)
        #expect(store.items.allSatisfy { !$0.dismissed })
    }
}

/// VOI-231 T5: a consent's row in the bell carries Allow and Deny, and keeps
/// them after the question times out, so a later answer can still be given.
@MainActor
@Suite("VOI-231 T5: bell rows with actions")
struct NotificationActionTests {
    @Test func aRowCarriesItsActionsAndAPressReachesTheCallback() {
        let store = NotificationStore()
        var pressed: [(String, SessionNotification.Action)] = []
        store.onAction = { key, action in pressed.append((key, action)) }
        let row = store.post(sessionLabel: "photos", kind: .permission, detail: "Send the email?",
                             permissionRequestID: "consent-1", actions: [.allow, .deny])
        #expect(store.items.first?.actions == [.allow, .deny])

        store.perform(.allow, on: row.id)
        #expect(pressed.map(\.0) == ["consent-1"])
        #expect(pressed.map(\.1) == [.allow])
    }

    @Test func aRowWithoutAKeyIgnoresPresses() {
        let store = NotificationStore()
        var pressed = 0
        store.onAction = { _, _ in pressed += 1 }
        let row = store.post(sessionLabel: "photos", kind: .completion)
        store.perform(.allow, on: row.id)
        #expect(pressed == 0)
        #expect(row.actions.isEmpty)
    }

    @Test func aSettledQuestionLosesItsActions() {
        let store = NotificationStore()
        store.post(sessionLabel: "photos", kind: .permission, permissionRequestID: "consent-2",
                   actions: [.allow, .deny])
        store.dismiss(matching: "consent-2")
        #expect(store.items.first?.actions.isEmpty == true)
        #expect(store.items.first?.dismissed == true)
    }
}
