import KnowledgeBase
import EmbeddingKit
import Foundation
import Observation
import SwiftUI

/// Plain files at a pinned Hugging Face revision; speech models have their own manager (FluidAudio).
@MainActor
@Observable
final class LocalModelManager {
    typealias State = LocalModelState

    let specs: [LocalModelSpec]
    private(set) var states: [String: State] = [:]
    private var tasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var onInstalled: ((LocalModelSpec) -> Void)?

    init(specs: [LocalModelSpec]) {
        self.specs = specs
        refresh()
    }

    func state(for spec: LocalModelSpec) -> State { states[spec.id] ?? .notInstalled }

    /// Read from disk every time: a folder can be removed by hand.
    func refresh() {
        for spec in specs where tasks[spec.id] == nil {
            let files = LocalModelFiles(spec: spec)
            states[spec.id] = files.isComplete ? .installed(bytesOnDisk: files.bytesOnDisk) : .notInstalled
        }
    }

    func install(_ spec: LocalModelSpec) {
        guard tasks[spec.id] == nil else { return }
        let files = LocalModelFiles(spec: spec)
        LocalModelDownloadFailures.record(spec.id, failed: false)
        states[spec.id] = .installing(bytesOnDisk: files.bytesOnDisk)
        tasks[spec.id] = Task { [weak self] in
            let watcher = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    self?.states[spec.id] = .installing(bytesOnDisk: files.bytesOnDisk)
                    try? await Task.sleep(for: .milliseconds(500))
                }
            }
            defer { watcher.cancel() }
            do {
                try await files.download()
                self?.tasks[spec.id] = nil
                self?.states[spec.id] = .installed(bytesOnDisk: files.bytesOnDisk)
                self?.onInstalled?(spec)
            } catch {
                self?.tasks[spec.id] = nil
                if error is CancellationError {
                    self?.refresh()
                } else {
                    self?.states[spec.id] = .failed(error.localizedDescription)
                    LocalModelDownloadFailures.record(spec.id, failed: true)
                }
            }
        }
    }

    func installIfMissing(_ spec: LocalModelSpec) {
        switch state(for: spec) {
        case .notInstalled, .failed: install(spec)
        case .installing, .installed: break
        }
    }

    func cancel(_ spec: LocalModelSpec) {
        tasks[spec.id]?.cancel()
        tasks[spec.id] = nil
        refresh()
    }

    func delete(_ spec: LocalModelSpec) {
        guard tasks[spec.id] == nil else { return }
        LocalModelFiles(spec: spec).delete()
        refresh()
    }
}

struct DocumentSearchSetting: View {
    @Environment(AppModel.self) private var model
    @State private var retrievalEnabled = AppSettings.boardRetrieval.enabled
    @State private var speculativeEnabled = AppSettings.boardRetrieval.speculative
    @State private var keywordSearchEnabled = AppSettings.boardRetrieval.keywordSearchEnabled

    private var models: LocalModelManager { model.localModels }

    var body: some View {
        SettingItem(label: "Search project documents", anchor: "documents") {
            Toggle("Search project documents", isOn: $retrievalEnabled)
                .labelsHidden()
                .toggleStyle(.switch)
                .onChange(of: retrievalEnabled) { _, on in setRetrieval(on) }
            Consequence(retrievalEnabled
                        ? "The voice agent can search each board's documents. Boards index in the background when they open."
                        : "Off: nothing is indexed. The voice agent answers from the board's knowledge base.")
            if retrievalEnabled {
                Toggle("Keyword search", isOn: $keywordSearchEnabled)
                    .toggleStyle(.switch)
                    .onChange(of: keywordSearchEnabled) { _, on in setKeywordSearch(on) }
                Consequence("Searches document words with SQLite. Off: search uses only meaning-based "
                            + "matches; if the document search model is not ready, no passages are returned. "
                            + "Applies to the next conversation.")
                // Only meaningful with RAG on. Off by default.
                Toggle("Speculative RAG", isOn: $speculativeEnabled)
                    .toggleStyle(.switch)
                    .onChange(of: speculativeEnabled) { _, on in setSpeculative(on) }
                Consequence("Search the board while you speak, so passages are ready when you stop. "
                            + "Off: the voice agent searches only when it decides to.")
                LocalModelRow(spec: GraniteEmbedder.spec, label: "Document search model",
                              purpose: "Finds passages by meaning. Indexing waits until it is downloaded.")
            }
        }
        .onAppear {
            models.refresh()
            retrievalEnabled = AppSettings.boardRetrieval.enabled
            speculativeEnabled = AppSettings.boardRetrieval.speculative
            keywordSearchEnabled = AppSettings.boardRetrieval.keywordSearchEnabled
        }
    }

    /// Turning it on downloads the model if missing and indexes the open board in the background.
    private func setRetrieval(_ on: Bool) {
        let current = AppSettings.boardRetrieval
        guard current.enabled != on else { return }
        AppSettings.setBoardRetrieval(current.with(enabled: on))
        guard on else { return }
        switch models.state(for: GraniteEmbedder.spec) {
        case .notInstalled, .failed: models.install(GraniteEmbedder.spec)
        case .installing, .installed: break
        }
        if current.rerankMode == .local { models.installIfMissing(ColbertReranker.spec) }
        let board = model.manager.selectedBoard
        model.boardRetrieval?.switchedOn(openBoard: board?.id,
                                         repoPath: board.flatMap { $0.cwd.isEmpty ? nil : $0.cwd })
    }

    private func setSpeculative(_ on: Bool) {
        let current = AppSettings.boardRetrieval
        guard current.speculative != on else { return }
        AppSettings.setBoardRetrieval(current.with(speculative: on))
    }

    private func setKeywordSearch(_ on: Bool) {
        let current = AppSettings.boardRetrieval
        guard current.keywordSearchEnabled != on else { return }
        AppSettings.setBoardRetrieval(current.with(keywordSearchEnabled: on))
    }
}

struct LocalModelRow: View {
    @Environment(AppModel.self) private var model
    let spec: LocalModelSpec
    let label: String
    let purpose: String

    private var models: LocalModelManager { model.localModels }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.md) {
                Text(label).font(Typography.body)
                Spacer()
                switch models.state(for: spec) {
                case .notInstalled, .failed:
                    Button("Download") { models.install(spec) }
                case let .installing(bytes):
                    ProgressView(value: min(Double(bytes) / Double(max(spec.approximateBytes, 1)), 0.99))
                        .frame(width: 120)
                    Button("Cancel") { models.cancel(spec) }
                case .installed:
                    // The app's own copy cannot be deleted.
                    if !LocalModelFiles(spec: spec).isBundled {
                        Button("Delete") { models.delete(spec) }
                    }
                }
            }
            switch models.state(for: spec) {
            case .notInstalled:
                Consequence("\(purpose) About \(SpeechModelManager.describe(spec.approximateBytes)).")
            case let .installing(bytes):
                Consequence("Downloading \(SpeechModelManager.describe(bytes)) of about "
                            + "\(SpeechModelManager.describe(spec.approximateBytes)).")
            case let .installed(bytes):
                Consequence("Downloaded, \(SpeechModelManager.describe(bytes)).")
            case let .failed(reason):
                Consequence("The download failed: \(reason)", warns: true)
            }
        }
    }
}
