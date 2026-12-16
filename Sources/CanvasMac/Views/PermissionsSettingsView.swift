import AppKit
import AVFoundation
import SwiftUI
import UserNotifications

/// Not inferred from recorder failures: ScreenCaptureKit may stop an authorized stream later, which is not a permission problem.
@MainActor
struct PermissionsSettingsView: View {
    @State private var screenRecording = PermissionState.checking
    @State private var microphone = PermissionState.checking
    @State private var notifications = PermissionState.checking
    @State private var accessibility = PermissionState.checking

    var body: some View {
        SettingsPageScroll(page: .permissions) {
            VStack(alignment: .leading, spacing: Space.xxl + 2) {
                SettingsSection(
                    title: "Record a demo",
                    subtitle: "Screen Recording includes the selected Bicycle window and its system audio. Microphone includes your side of the conversation."
                ) {
                    PermissionRow(
                        title: "Screen Recording",
                        detail: "Required to record a Bicycle demo and its system audio.",
                        state: screenRecording,
                        actionTitle: screenRecording == .allowed ? nil : "Request access",
                        action: requestScreenRecording
                    )
                    PermissionRow(
                        title: "Microphone",
                        detail: "Required for voice conversations and your voice in recorded demos.",
                        state: microphone,
                        actionTitle: microphone == .allowed ? nil : (microphone == .denied ? "Open Settings" : "Request access"),
                        action: requestMicrophone
                    )
                }

                SettingsSection(
                    title: "Bicycle assistance",
                    subtitle: "These capabilities are optional, but enable the related convenience features."
                ) {
                    PermissionRow(
                        title: "Notifications",
                        detail: "Lets Bicycle notify you when background work needs attention or finishes.",
                        state: notifications,
                        actionTitle: notifications == .allowed ? nil : (notifications == .denied ? "Open Settings" : "Request access"),
                        action: requestNotifications
                    )
                    PermissionRow(
                        title: "Accessibility",
                        detail: "Required only for the global Option-key voice hotkey.",
                        state: accessibility,
                        actionTitle: accessibility == .allowed ? nil : "Open Settings",
                        action: openAccessibilitySettings
                    )
                }

                SettingsSection(title: "Refresh") {
                    Consequence("Refresh after changing a switch in System Settings.")
                    HStack(spacing: Space.md) {
                        Button("Refresh", action: refresh)
                        Button("Open Privacy & Security", action: openPrivacySettings)
                        Spacer()
                    }
                    Consequence(
                        "If Screen Recording is allowed but a recording later says macOS stopped the stream, permissions were not the cause. Close other recording or screen-sharing apps and retry.",
                        warns: true
                    )
                }
            }
            .id("permissions")
        }
        .task { refresh() }
    }

    private func refresh() {
        screenRecording = MacPermissions.screenRecordingAllowed ? .allowed : .needsAttention
        microphone = PermissionState(MacPermissions.microphoneStatus)
        accessibility = MacPermissions.accessibilityAllowed ? .allowed : .needsAttention

        Task {
            notifications = PermissionState(await MacPermissions.notificationStatus())
        }
    }

    private func requestScreenRecording() {
        present(.screenRecording)
    }

    private func present(_ kind: PermissionAsks.Kind) {
        Task {
            _ = await PermissionCard.shared.present(kind)
            refresh()
        }
    }

    private func requestMicrophone() {
        // macOS shows its prompt once; after a denial only System Settings can change it.
        if microphone == .denied {
            present(.microphone)
            return
        }
        Task {
            await MacPermissions.askOrOpenMicrophone()
            refresh()
        }
    }

    private func requestNotifications() {
        if notifications == .denied {
            present(.notifications)
            return
        }
        Task {
            await MacPermissions.askOrOpenNotifications()
            refresh()
        }
    }

    private func openPrivacySettings() {
        MacPermissions.openPrivacySettings()
    }

    private func openAccessibilitySettings() {
        present(.accessibility)
    }
}

private enum PermissionState: Equatable, Sendable {
    case checking
    case allowed
    case notDetermined
    case denied
    case needsAttention

    init(_ status: AVAuthorizationStatus) {
        switch status {
        case .authorized: self = .allowed
        case .notDetermined: self = .notDetermined
        case .denied: self = .denied
        case .restricted: self = .needsAttention
        @unknown default: self = .needsAttention
        }
    }

    init(_ status: UNAuthorizationStatus) {
        switch status {
        case .authorized, .provisional, .ephemeral: self = .allowed
        case .notDetermined: self = .notDetermined
        case .denied: self = .denied
        @unknown default: self = .needsAttention
        }
    }

    var label: String {
        switch self {
        case .checking: "Checking…"
        case .allowed: "Allowed"
        case .notDetermined: "Not requested"
        case .denied: "Not allowed"
        case .needsAttention: "Needs attention"
        }
    }

    var symbol: String {
        switch self {
        case .allowed: "checkmark.circle.fill"
        case .checking: "clock"
        case .notDetermined, .denied, .needsAttention: "exclamationmark.triangle.fill"
        }
    }

    var color: Color {
        self == .allowed ? Palette.success : Palette.warning
    }
}

private struct PermissionRow: View {
    let title: String
    let detail: String
    let state: PermissionState
    let actionTitle: String?
    let action: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: Space.lg) {
            Image(systemName: state.symbol)
                .foregroundStyle(state.color)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: Space.xs) {
                Text(title).font(Typography.body)
                Text(detail)
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Space.md)
            VStack(alignment: .trailing, spacing: Space.sm) {
                Text(state.label)
                    .font(Typography.label)
                    .foregroundStyle(state.color)
                if let actionTitle {
                    Button(actionTitle, action: action)
                        .controlSize(.small)
                }
            }
        }
        .padding(.vertical, Space.xs)
    }
}
