import AppKit
import AVFoundation
import Foundation
import Observation
import Base

/// Each macOS permission is asked the first time it is needed, only if not granted; onboarding and launch ask for none.
@MainActor
@Observable
final class PermissionAsks {
    static let shared = PermissionAsks()

    enum Kind: String, Sendable {
        case microphone, notifications, accessibility, screenRecording
    }

    struct Prompt: Identifiable, Equatable {
        let kind: Kind
        let symbol: String
        let title: String
        let detail: String
        let primary: String
        let secondary: String
        var id: Kind { kind }
    }

    private(set) var prompts: [Prompt] = []

    @ObservationIgnored private var waiters: [Kind: CheckedContinuation<Bool, Never>] = [:]
    @ObservationIgnored private var tipShownThisLaunch = false

    @ObservationIgnored var callKeyEnabled: () -> Bool = { true }
    @ObservationIgnored var callKeyName: () -> String = { "Option" }
    @ObservationIgnored var notificationsChanged: () -> Void = {}
    @ObservationIgnored var granted: (Kind) -> Void = { _ in }

    enum Keys {
        static let notificationsAsked = "permissionAsk.notificationsAsked"
        static let screenRecordingAsked = "permissionAsk.screenRecordingAsked"
        static let accessibilityRequested = "permissionAsk.accessibilityRequested"
        static let callKeyTipDismissed = "permissionAsk.optionKeyTipDismissed"
        static let callKeyUsed = "permissionAsk.optionKeyUsed"
    }

    private var defaults: UserDefaults { .standard }

    // MARK: - The four moments

    /// False leaves the conversation off.
    func microphone() async -> Bool {
        if MacPermissions.microphoneStatus == .authorized { return true }
        // Once macOS has answered it never asks again; use the permission card.
        guard MacPermissions.microphoneStatus == .notDetermined else {
            return await PermissionCard.shared.present(.microphone)
        }
        return await ask(Prompt(kind: .microphone, symbol: "mic.fill",
                                title: "Bicycle needs your microphone to hear you.",
                                detail: "",
                                primary: "Allow",
                                secondary: "Not now"))
    }

    func voiceConversationStarted() {
        guard !tipShownThisLaunch, callKeyEnabled(),
              !defaults.bool(forKey: Keys.callKeyUsed),
              !defaults.bool(forKey: Keys.callKeyTipDismissed),
              !MacPermissions.accessibilityAllowed else { return }
        tipShownThisLaunch = true
        let key = callKeyName()
        show(Prompt(kind: .accessibility, symbol: "option",
                    title: "Hold \(key) to talk from any app.",
                    detail: "Setting it up needs Accessibility permission.",
                    primary: "Set up \(key) key", secondary: "Don't show again"))
    }

    func callKeyUsed() {
        defaults.set(true, forKey: Keys.callKeyUsed)
        prompts.removeAll { $0.kind == .accessibility }
    }

    /// Asked once ever, after the dispatch.
    func backgroundWorkStarted() {
        // A process with no bundle id has no Notification Centre (it raises).
        guard Bundle.main.bundleIdentifier != nil,
              !defaults.bool(forKey: Keys.notificationsAsked),
              !prompts.contains(where: { $0.kind == .notifications }) else { return }
        Task {
            let status = await MacPermissions.notificationStatus()
            guard status != .authorized, status != .provisional,
                  !defaults.bool(forKey: Keys.notificationsAsked) else { return }
            defaults.set(true, forKey: Keys.notificationsAsked)
            show(Prompt(kind: .notifications, symbol: "bell.fill",
                        title: "Started in the background.",
                        detail: "Want a notification when it finishes or needs you?",
                        primary: "Turn on notifications", secondary: "Not now"))
        }
    }

    /// First press only: macOS can report it missing after a grant, so later presses go to capture.
    func screenRecording() async -> Bool {
        if MacPermissions.screenRecordingAllowed || defaults.bool(forKey: Keys.screenRecordingAsked) { return true }
        return await PermissionCard.shared.present(.screenRecording)
    }

    /// Offers the relaunch when macOS applies the grant only to a new process.
    func laserScreenRecording() async -> Bool {
        if await MacPermissions.screenRecordingWorks() { return true }
        Trace.line("laser: no screen recording permission, asking")
        _ = await PermissionCard.shared.present(.screenRecording)
        return await MacPermissions.screenRecordingWorks()
    }

    func request(_ kind: Kind) async -> Bool {
        await allow(kind)
    }

    // MARK: - Answers

    func answer(_ kind: Kind, yes: Bool) {
        prompts.removeAll { $0.kind == kind }
        Task {
            let result = yes ? await allow(kind) : decline(kind)
            waiters.removeValue(forKey: kind)?.resume(returning: result)
        }
    }

    /// macOS's own prompt while it would still show; otherwise the permission card.
    private func allow(_ kind: Kind) async -> Bool {
        if kind == .microphone, MacPermissions.microphoneStatus == .notDetermined {
            await MacPermissions.requestMicrophone()
            if MacPermissions.microphoneStatus == .authorized { return true }
        }
        let granted = await PermissionCard.shared.present(kind)
        if kind == .notifications { notificationsChanged() }
        return granted
    }

    private func decline(_ kind: Kind) -> Bool {
        if kind == .accessibility { defaults.set(true, forKey: Keys.callKeyTipDismissed) }
        return false
    }

    // MARK: - Showing

    private func show(_ prompt: Prompt) {
        guard !prompts.contains(where: { $0.kind == prompt.kind }) else { return }
        prompts.append(prompt)
    }

    /// A second ask of the same kind while one is up gets false at once.
    private func ask(_ prompt: Prompt) async -> Bool {
        guard waiters[prompt.kind] == nil else { return false }
        return await withCheckedContinuation { continuation in
            waiters[prompt.kind] = continuation
            show(prompt)
        }
    }
}

@MainActor
final class BackgroundRunAskObserver: RunEventObserver {
    func runEvent(_ event: RunEvent) {
        if case .started = event { PermissionAsks.shared.backgroundWorkStarted() }
    }
}
