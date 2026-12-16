import AppKit
import Base
import Stage
import Foundation
import SwiftUI

struct SpeechModelCard: View {
    let model: SpeechModel
    let manager: SpeechModelManager
    let isSelected: Bool
    let onChooseFolder: () -> Void

    private var isStreaming: Bool { model.id == SpeechModelCatalog.streamingEou.id }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.lg) {
            HStack(alignment: .firstTextBaseline, spacing: Space.md) {
                Text(model.settingsLabel).font(Typography.title)
                if model.isDefault {
                    Text("Default")
                        .font(Typography.labelSmall.weight(.semibold))
                        .padding(.horizontal, Space.sm).padding(.vertical, Space.xxs)
                        .background(Color.accentColor.opacity(0.18))
                        .clipShape(Capsule())
                }
                Text(model.approximateSizeDescription)
                    .font(Typography.body).foregroundStyle(.secondary)
                Spacer()
                if isSelected {
                    Text("In use")
                        .font(Typography.label.weight(.semibold))
                        .padding(.horizontal, Space.md).padding(.vertical, Space.xxs)
                        .background(Palette.success.opacity(0.18))
                        .foregroundStyle(Palette.success)
                        .clipShape(Capsule())
                }
            }

            Text("Model: \(model.displayName)")
                .font(Typography.label)
                .foregroundStyle(.secondary)

            if model.id == SpeechModelCatalog.streamingNemotron.id {
                Label(
                    "Streaming recognition; performance depends on this Mac and the selected language.",
                    systemImage: "waveform"
                )
                .font(Typography.label)
                .foregroundStyle(.secondary)
            } else {
                SpeedBars(
                    filled: isStreaming ? 4 : 1,
                    figure: isStreaming ? "0.2 s" : "3.6 s",
                    caption: "from you stopping to words on screen"
                )
            }

            Text(model.summary)
                .font(Typography.body)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            stateRow
            actionRow
        }
        .padding(Space.xl)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.07)))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(isSelected ? Color.accentColor : Color.clear, lineWidth: 1.5)
        )
    }

    @ViewBuilder
    private var stateRow: some View {
        switch manager.state(for: model) {
        case .notInstalled:
            Label("Not downloaded", systemImage: "arrow.down.circle")
                .font(Typography.label).foregroundStyle(.secondary)

        case let .installing(fraction, bytes):
            VStack(alignment: .leading, spacing: Space.xs) {
                ProgressView(value: fraction)
                // Bytes as well as a bar: a bar alone cannot tell slow from stuck, and this takes minutes.
                Text("\(SpeechModelManager.describe(bytes)) of about "
                     + model.approximateSizeDescription)
                    .font(Typography.label).foregroundStyle(.secondary)
                    .monospacedDigit()
            }

        case let .installed(bytes):
            Label("Downloaded · \(SpeechModelManager.describe(bytes)) on disk",
                  systemImage: "checkmark.circle")
                .font(Typography.label).foregroundStyle(.secondary)

        case let .usingCustomFolder(path):
            Label("Using your folder · \(path)", systemImage: "folder")
                .font(Typography.label).foregroundStyle(.secondary)
                .lineLimit(2).truncationMode(.middle)

        case let .failed(reason):
            Label(reason, systemImage: "exclamationmark.triangle")
                .font(Typography.label).foregroundStyle(Palette.warning)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var actionRow: some View {
        HStack(spacing: Space.lg) {
            switch manager.state(for: model) {
            case .notInstalled, .failed:
                Button("Download") { manager.install(model) }
                    .disabled(manager.isInstalling)
                Button("Use a Folder I Already Have…", action: onChooseFolder)

            case .installing:
                Button("Cancel") { manager.cancelInstall() }

            case .installed:
                if !isSelected {
                    Button("Use This Model") { manager.select(model) }
                        .buttonStyle(.borderedProminent)
                }
                Button("Use a Folder I Already Have…", action: onChooseFolder)
                Spacer()
                Button(role: .destructive) {
                    manager.delete(model)
                } label: {
                    Label("Delete", systemImage: "trash").labelStyle(.iconOnly)
                }
                .help("Delete the downloaded files")

            case .usingCustomFolder:
                Button("Stop Using That Folder") { manager.clearCustomFolder(for: model) }
                Spacer()
                // No Delete: Canvas did not create that folder and must not remove it.
            }
        }
        .controlSize(.small)
    }
}

/// Play is separate from selection: auditioning six voices must not leave the sixth selected.
struct VoiceRow: View {
    let name: String
    let isSelected: Bool
    let isSpeaking: Bool
    let onChoose: () -> Void
    let onPlay: (() -> Void)?
    var onStop: (() -> Void)?

    init(voice: PocketTTSVoice, isSelected: Bool, isSpeaking: Bool,
         onChoose: @escaping () -> Void, onPlay: (() -> Void)?, onStop: (() -> Void)? = nil) {
        self.init(name: voice.displayName, isSelected: isSelected, isSpeaking: isSpeaking,
                  onChoose: onChoose, onPlay: onPlay, onStop: onStop)
    }

    init(name: String, isSelected: Bool, isSpeaking: Bool,
         onChoose: @escaping () -> Void, onPlay: (() -> Void)?, onStop: (() -> Void)? = nil) {
        self.name = name
        self.isSelected = isSelected
        self.isSpeaking = isSpeaking
        self.onChoose = onChoose
        self.onPlay = onPlay
        self.onStop = onStop
    }

    var body: some View {
        HStack(spacing: Space.lg) {
            playControl

            Text(name)
                .font(Typography.body)

            if isSpeaking && onStop != nil {
                Text("Playing")
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if isSelected {
                Label("Selected", systemImage: "checkmark")
                    .font(Typography.label)
                    .foregroundStyle(Palette.success)
            } else {
                Button("Use", action: onChoose)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, Space.xl)
        .padding(.vertical, Space.sm)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var playControl: some View {
        if isSpeaking, let onStop {
            Button(action: onStop) {
                Image(systemName: "stop.circle.fill")
                    .font(Typography.body)
            }
            .buttonStyle(.borderless)
            .help("Stop \(name)")
            .accessibilityLabel("Stop \(name)")
        } else if let onPlay {
            Button(action: onPlay) {
                if isSpeaking {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "play.circle")
                        .font(Typography.body)
                }
            }
            .buttonStyle(.borderless)
            .help("Hear \(name)")
            .accessibilityLabel("Hear \(name)")
        } else {
            // Keeps the names in one column when a row has no sample.
            Image(systemName: "play.circle")
                .font(Typography.body)
                .hidden()
        }
    }
}

/// FluidAudio exposes no progress callback, so this shows bytes on disk and the bundles the English configuration needs.
struct PocketTTSCache: Equatable {
    let bytes: Int64
    let isComplete: Bool

    var sizeDescription: String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private static var directory: URL { PocketTTSModelFiles.directory() }

    static func inspection() -> Self {
        let manager = FileManager.default
        let complete = PocketTTSModelFiles.isComplete()
        guard let files = manager.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]
        ) else {
            return Self(bytes: 0, isComplete: false)
        }

        var bytes: Int64 = 0
        for case let file as URL in files {
            guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true
            else { continue }
            bytes += Int64(values.fileSize ?? 0)
        }
        return Self(bytes: bytes, isComplete: complete)
    }
}
