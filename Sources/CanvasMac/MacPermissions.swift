import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import ScreenCaptureKit
import UserNotifications

/// Shared by Settings and onboarding so the two cannot ask in different ways.
@MainActor
enum MacPermissions {
    static var screenRecordingAllowed: Bool { CGPreflightScreenCaptureAccess() }

    static var microphoneStatus: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .audio) }

    static var accessibilityAllowed: Bool { AXIsProcessTrusted() }

    /// Off the main actor: the settings call can take a moment.
    static func notificationStatus() async -> UNAuthorizationStatus {
        await Task.detached {
            await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        }.value
    }

    /// The preflight can say no after the grant, so a no is rechecked with ScreenCaptureKit itself.
    static func screenRecordingWorks() async -> Bool {
        if screenRecordingAllowed { return true }
        return await Task.detached {
            (try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)) != nil
        }.value
    }

    static func requestScreenRecording() {
        _ = CGRequestScreenCaptureAccess()
    }

    static func requestMicrophone() async {
        _ = await AVCaptureDevice.requestAccess(for: .audio)
    }

    static func requestNotifications() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }

    static func requestAccessibility() {
        // Spelled out: the imported constant is a mutable global under Swift 6.
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt" as CFString: true] as CFDictionary)
    }

    // MARK: - Ask once, then open the pane

    // macOS shows each prompt once per app; after that, open the System Settings pane instead.

    static func askOrOpenMicrophone() async {
        if microphoneStatus == .notDetermined {
            await requestMicrophone()
        } else {
            openMicrophoneSettings()
        }
    }

    static func askOrOpenNotifications() async {
        if await notificationStatus() == .notDetermined {
            await requestNotifications()
        } else {
            openNotificationSettings()
        }
    }

    static func openPrivacySettings() {
        openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy")
    }

    static func openAccessibilitySettings() {
        openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }

    static func openMicrophoneSettings() {
        openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
    }

    static func openScreenRecordingSettings() {
        openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    }

    static func openNotificationSettings() {
        openSystemSettings("x-apple.systempreferences:com.apple.Notifications-Settings.extension")
    }

    private static func openSystemSettings(_ address: String) {
        guard let url = URL(string: address) else { return }
        NSWorkspace.shared.open(url)
    }
}
