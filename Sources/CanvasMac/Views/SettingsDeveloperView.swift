import AppKit
import Runtime
import Stage
import EmbeddingKit
import SwiftUI

struct DeveloperSettingsView: View {
    let manager: SpeechModelManager

    @State private var debugMode = AppSettings.current.debugMode
    @State private var pathProblem: String?
    @State private var pocketTTSCache = PocketTTSCache.inspection()

    var body: some View {
        SettingsPageScroll(page: .developer) {
            SettingsSection(title: "Diagnostics") {
                SettingItem(label: "Voice pipeline debug information", anchor: "debug") {
                    Toggle("Show voice pipeline debug information", isOn: $debugMode)
                        .onChange(of: debugMode) { _, _ in
                            try? AppSettings.shared.set(.app, "debugMode", debugMode)
                            DebugModeFlag.shared.isOn = debugMode
                            Telemetry.shared.setDebugLogging(debugMode)
                        }
                    Consequence("Shows streaming recognition, model and speech activity plus per-turn "
                                + "latency in the conversation panel.")
                    Consequence("Debug mode also writes logs to ~/.canvas-mac/logs on this Mac, kept "
                                + "for a week and never uploaded.")
                    Button("Reveal logs in Finder") { revealLogs() }
                        .controlSize(.small)
                }
            }

            SettingsSection(title: "On-device models",
                            subtitle: "Downloaded once and kept on this Mac. The first download is several "
                                + "hundred megabytes, and a model takes a moment to prepare the first time "
                                + "it runs.") {
                ForEach(SpeechModelCatalog.selectable) { speechModel in
                    SpeechModelCard(
                        model: speechModel,
                        manager: manager,
                        isSelected: manager.selectedModel?.id == speechModel.id,
                        onChooseFolder: { chooseFolder(for: speechModel) }
                    )
                }
                if let pathProblem {
                    Label(pathProblem, systemImage: "exclamationmark.triangle")
                        .font(Typography.body)
                        .foregroundStyle(Palette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }

                SettingItem(label: "Natural voice (Pocket TTS)") {
                    Consequence(pocketTTSCache.isComplete
                                ? "On this Mac (\(pocketTTSCache.sizeDescription)). Choose it under "
                                    + "Speaking on the Conversation page."
                                : "Not fully downloaded (\(pocketTTSCache.sizeDescription) so far). It "
                                    + "downloads when you choose it under Speaking on the Conversation page.")
                }

                LocalModelRow(spec: GraniteEmbedder.spec, label: "Document search model",
                              purpose: "Used by Search project documents on the Knowledge base page.")
            }
            .id("downloads")
        }
        .onAppear {
            manager.refreshStates()
            pocketTTSCache = PocketTTSCache.inspection()
        }
    }

    private func searchDirectory(for speechModel: SpeechModel) -> URL {
        let own = manager.directory(for: speechModel)
        if FileManager.default.fileExists(atPath: own.path) { return own }
        let allModels = own.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: allModels.path) { return allModels }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    private func revealLogs() {
        let logs = SupportDirectories.supportDirectory.appendingPathComponent("logs", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: logs, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        NSWorkspace.shared.activateFileViewerSelecting([logs])
    }

    private func chooseFolder(for speechModel: SpeechModel) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Use This Folder"
        panel.showsHiddenFiles = true
        panel.directoryURL = searchDirectory(for: speechModel)
        panel.message = "Choose a folder containing the compiled \(speechModel.settingsLabel) model, "
            + "with these bundles: \(speechModel.requiredBundles.joined(separator: ", "))."

        guard panel.runModal() == .OK, let folder = panel.url else { return }

        switch manager.useCustomFolder(folder, for: speechModel) {
        case .usable:
            pathProblem = nil
        case let .missingBundles(missing):
            pathProblem = "That folder is missing \(missing.joined(separator: ", ")). "
                + "It needs all \(speechModel.requiredBundles.count) compiled model bundles."
        case .noSuchFolder:
            pathProblem = "That folder could not be read."
        }
    }
}
