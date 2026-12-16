import SwiftUI

/// Kept in `Views/` so `DesignLintTests` scans these `NSPanel` surfaces too.

/// Names the target before the words land. Must never take key focus: the person is mid-sentence in another app.
struct RecordingHUD: View {
    let boardName: String

    var body: some View {
        HStack(spacing: Space.md) {
            Image(systemName: "waveform")
                .font(Typography.body)
                .foregroundStyle(Palette.onAccent)
            Text("Recording")
                .font(Typography.body)
                .foregroundStyle(Palette.onAccent)
            Image(systemName: "arrow.right")
                .font(Typography.labelSmall)
                .foregroundStyle(Palette.onAccent.opacity(0.7))
            Text(boardName)
                .font(Typography.body.weight(.semibold))
                .foregroundStyle(Palette.onAccent)
                .lineLimit(1)
        }
        .padding(.horizontal, Space.xxl)
        .padding(.vertical, Space.lg)
        .background(
            RoundedRectangle(cornerRadius: Space.xl)
                .fill(Color.accentColor)
        )
        .fixedSize()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Recording, target \(boardName)")
    }
}

/// A global key that silently declines looks broken, and the person is in another app.
struct HotkeyRefusalHUD: View {
    let reason: String
    var systemImage = "exclamationmark.circle.fill"
    var warns = true

    var body: some View {
        HStack(spacing: Space.md) {
            Image(systemName: systemImage)
                .font(Typography.body)
                .foregroundStyle(warns ? AnyShapeStyle(Palette.warning) : AnyShapeStyle(.secondary))
            Text(reason)
                .font(Typography.body)
                .lineLimit(1)
        }
        .padding(.horizontal, Space.xxl)
        .padding(.vertical, Space.lg)
        .background(
            RoundedRectangle(cornerRadius: Space.xl)
                .fill(.regularMaterial)
        )
        .fixedSize()
        .accessibilityElement(children: .combine)
    }
}

/// A floating panel so the main window never covers the person's work. Nothing sends itself: ASR errs on names and paths, so ⌘↩ commits.
struct HotkeyBriefBox: View {
    @Environment(AppModel.self) private var model
    let targetName: String
    let onClose: () -> Void

    @FocusState private var editorFocused: Bool

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: Space.lg) {
            HStack(spacing: Space.sm) {
                Image(systemName: "square.on.square")
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
                Text(targetName)
                    .font(Typography.title)
                    .lineLimit(1)
                Spacer()
                Text("⌘↩ to send · esc to close")
                    .font(Typography.labelSmall)
                    .foregroundStyle(.secondary)
            }

            TextEditor(text: $model.brief)
                .font(Typography.body)
                .scrollContentBackground(.hidden)
                .padding(Space.md)
                .background(
                    RoundedRectangle(cornerRadius: Space.md)
                        .fill(.quaternary.opacity(0.4))
                )
                .frame(height: 96)
                .focused($editorFocused)

            HStack(spacing: Space.md) {
                if model.voice.isDictating {
                    ProgressView().controlSize(.small)
                    Text("Listening…")
                        .font(Typography.label)
                        .foregroundStyle(.secondary)
                } else if model.isTranscribingDictation {
                    ProgressView().controlSize(.small)
                    Text("Writing down what you said…")
                        .font(Typography.label)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Close", action: onClose)
                    .controlSize(.small)
                    .keyboardShortcut(.cancelAction)
                Button(model.isSending ? "Sending…" : "Send") {
                    model.send()
                    onClose()
                }
                .controlSize(.small)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!model.canSend)
            }
        }
        .padding(Space.xxl)
        .frame(width: 520)
        // Focused at once: the next thing the person does is type or paste.
        .onAppear { editorFocused = true }
    }
}

struct HotkeyHintBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: Space.md) {
            if !model.hotkey.isEnabled {
                Image(systemName: "keyboard")
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
                Text("Global key is off")
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
            } else if model.hotkey.isAvailable {
                Image(systemName: "keyboard")
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
                Text(model.hotkey.hintLine)
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
            } else {
                Image(systemName: "keyboard.badge.ellipsis")
                    .font(Typography.label)
                    .foregroundStyle(Palette.warning)
                Text("Global key needs Accessibility")
                    .font(Typography.label)
                    .foregroundStyle(Palette.warning)
                Button("Allow") { Task { _ = await PermissionCard.shared.present(.accessibility) } }
                    .buttonStyle(.link)
                    .font(Typography.label)
                    .help(model.hotkey.unavailableHelp)
            }
            Spacer()
        }
        .padding(.horizontal, Space.xxl)
        .padding(.vertical, Space.sm)
        .accessibilityElement(children: .combine)
    }
}
