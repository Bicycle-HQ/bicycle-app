import Base
import Stage
import FluidAudio
import Foundation
import Observation

@MainActor
@Observable
final class SpeechModelManager {

    enum InstallState: Equatable {
        case notInstalled
        case installing(fraction: Double, bytesOnDisk: Int64)
        case installed(bytesOnDisk: Int64)
        case usingCustomFolder(path: String)
        case failed(String)
    }

    private(set) var states: [String: InstallState] = [:]
    private(set) var settings: SpeechModelSettings
    /// Also edited from the Voice tab's picker, so `refreshStates()` re-reads it rather than trusting a stale copy.
    private(set) var voiceTuning: VoiceTuningSettings

    private let store = SpeechModelSettingsStore()
    private var installTask: Task<Void, Never>?

    private enum Kind {
        case batch(AsrModelVersion)
        case streamingEou
        case streamingNemotron
    }

    private func kind(of model: SpeechModel) -> Kind {
        switch model.id {
        case SpeechModelCatalog.streamingEou.id: return .streamingEou
        case SpeechModelCatalog.streamingNemotron.id: return .streamingNemotron
        default: return .batch(model.id == "parakeet-v2" ? .v2 : .v3)
        }
    }

    /// A cancelled install can still be running when the next begins; every write is gated on its generation.
    private var installGeneration = 0

    init() {
        settings = store.load()
        voiceTuning = AppSettings.current
        refreshStates()
    }

    /// Not `settings.resolvedModel`, which only names batch models; the Voice tab's picker decides streaming. `nil` on Bicycle Cloud.
    var selectedModel: SpeechModel? {
        switch voiceTuning.asrModel {
        case .eou: return SpeechModelCatalog.streamingEou
        case .nemotron: return SpeechModelCatalog.streamingNemotron
        case .parakeet: return settings.resolvedModel
        case .bicycleCloud: return nil
        }
    }

    var usesBicycleCloud: Bool { !voiceTuning.asrModel.requiresModelDownload }

    func selectBicycleCloud() {
        guard voiceTuning.asrModel != .bicycleCloud else { return }
        try? AppSettings.shared.set(.asr, "asrModel", ASRModelChoice.bicycleCloud.rawValue)
        voiceTuning = AppSettings.current
    }

    func state(for model: SpeechModel) -> InstallState {
        states[model.id] ?? .notInstalled
    }

    // MARK: - Reading what is on disk

    /// Measures rather than remembers: model folders can be deleted by hand or duplicated under other names.
    func refreshStates() {
        voiceTuning = AppSettings.current

        for model in SpeechModelCatalog.selectable {
            if case .installing = states[model.id] { continue }

            if model.id == settings.selectedID, let custom = settings.customPath,
               SpeechModelLocation.validate(URL(fileURLWithPath: custom, isDirectory: true), against: model) == .usable {
                states[model.id] = .usingCustomFolder(path: custom)
                continue
            }

            let folder = directory(for: model)
            switch SpeechModelLocation.validate(folder, against: model) {
            case .usable:
                states[model.id] = .installed(bytesOnDisk: Self.bytesOnDisk(folder))
            case .missingBundles, .noSuchFolder:
                states[model.id] = .notInstalled
            }
        }
    }

    func directory(for model: SpeechModel) -> URL {
        switch kind(of: model) {
        case let .batch(version):
            return AsrModels.defaultCacheDirectory(for: version)
        case .streamingEou:
            return Self.streamingEouDirectory()
        case .streamingNemotron:
            return Self.streamingNemotronDirectory(
                chunkSize: voiceTuning.nemotronChunkSize,
                language: voiceTuning.nemotronLanguage)
        }
    }

    /// Each chunk size is a separate repository, so changing it costs a download.
    static func repo(for chunkSize: StreamingChunkSizeChoice) -> Repo {
        switch chunkSize {
        case .ms160: return .parakeetEou160
        case .ms320: return .parakeetEou320
        case .ms1280: return .parakeetEou1280
        }
    }

    /// `ModelHub.download` appends the repo folder name, so pass it the models root, not this directory.
    static func streamingEouDirectory(
        chunkSize: StreamingChunkSizeChoice = .ms160
    ) -> URL {
        MLModelConfigurationUtils.defaultModelsDirectory()
            .appendingPathComponent(repo(for: chunkSize).folderName, isDirectory: true)
    }

    /// Mirrors FluidAudio's downloader so the Models screen measures the folder the runner loads.
    static func streamingNemotronDirectory(
        chunkSize: NemotronChunkSizeChoice = .ms2240,
        language: NemotronLanguageChoice = .automatic
    ) -> URL {
        let languageDirectory = StreamingNemotronMultilingualAsrManager.languageDirectory(for: language.languageCode)
        return MLModelConfigurationUtils.defaultModelsDirectory()
            .appendingPathComponent(Repo.nemotronMultilingual.folderName, isDirectory: true)
            .appendingPathComponent(languageDirectory, isDirectory: true)
            .appendingPathComponent("\(chunkSize.milliseconds)ms", isDirectory: true)
    }

    /// Checks the cache before the network: `ModelHub.download` lists the repo online first (~4 s) and refuses offline even when cached.
    static func downloadStreamingEou(
        chunkSize: StreamingChunkSizeChoice = .ms160
    ) async throws -> URL {
        let destination = streamingEouDirectory(chunkSize: chunkSize)
        guard !streamingEouCacheIsComplete(at: destination) else { return destination }

        let root = MLModelConfigurationUtils.defaultModelsDirectory()
        try await ModelHub.download(repo(for: chunkSize), to: root)
        return destination
    }

    /// Publisher access errors reach the Models card unchanged on purpose.
    static func downloadStreamingNemotron(
        chunkSize: NemotronChunkSizeChoice = .ms2240,
        language: NemotronLanguageChoice = .automatic
    ) async throws -> URL {
        try await StreamingNemotronMultilingualAsrManager.downloadVariant(
            languageCode: language.languageCode, chunkMs: chunkSize.milliseconds,
            to: MLModelConfigurationUtils.defaultModelsDirectory())
    }

    /// Restates FluidAudio's internal `isCacheComplete`: an empty `.mlmodelc` or any `.partial` file means incomplete.
    static func streamingEouCacheIsComplete(at directory: URL) -> Bool {
        let manager = FileManager.default
        for file in ModelNames.ParakeetEOU.requiredModels {
            let path = directory.appendingPathComponent(file)
            guard file.hasSuffix(".mlmodelc") else {
                guard manager.fileExists(atPath: path.path) else { return false }
                continue
            }
            var isDirectory: ObjCBool = false
            guard manager.fileExists(atPath: path.path, isDirectory: &isDirectory),
                  isDirectory.boolValue,
                  manager.fileExists(
                      atPath: path.appendingPathComponent("coremldata.bin").path)
            else { return false }
        }

        guard let walk = manager.enumerator(at: directory, includingPropertiesForKeys: nil)
        else { return false }
        for case let item as URL in walk where item.pathExtension == "partial" {
            return false
        }
        return true
    }

    // MARK: - Install

    /// FluidAudio reports no progress, so progress is estimated from the folder's growth against the catalog size.
    func install(_ model: SpeechModel) {
        guard installTask == nil else { return }
        installGeneration += 1
        let generation = installGeneration
        states[model.id] = .installing(fraction: 0, bytesOnDisk: 0)

        let folder = directory(for: model)
        let expected = model.approximateBytes ?? 0
        let modelKind = kind(of: model)
        // Captured with the destination: changing the picker mid-download must not mark a different variant installed.
        let nemotronChunkSize = voiceTuning.nemotronChunkSize
        let nemotronLanguage = voiceTuning.nemotronLanguage

        installTask = Task { [weak self] in
            let watcher = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    guard self?.installGeneration == generation else { return }
                    let bytes = Self.bytesOnDisk(folder)
                    // Capped below 1: the sizes are approximate.
                    let fraction = expected > 0 ? min(Double(bytes) / Double(expected), 0.99) : 0
                    self?.states[model.id] = .installing(fraction: fraction, bytesOnDisk: bytes)
                    try? await Task.sleep(for: .milliseconds(500))
                }
            }
            defer { watcher.cancel() }

            do {
                switch modelKind {
                case let .batch(version):
                    _ = try await AsrModels.download(to: nil, version: version)
                case .streamingEou:
                    _ = try await Self.downloadStreamingEou()
                case .streamingNemotron:
                    _ = try await Self.downloadStreamingNemotron(
                        chunkSize: nemotronChunkSize,
                        language: nemotronLanguage)
                }
                await MainActor.run {
                    guard self?.installGeneration == generation else { return }
                    self?.states[model.id] = .installed(bytesOnDisk: Self.bytesOnDisk(folder))
                    self?.installTask = nil
                }
            } catch {
                await MainActor.run {
                    guard self?.installGeneration == generation else { return }
                    if error is CancellationError {
                        self?.installTask = nil
                        self?.refreshStates()
                    } else {
                        self?.states[model.id] = .failed(error.localizedDescription)
                        self?.installTask = nil
                    }
                }
            }
        }
    }

    var isInstalling: Bool { installTask != nil }

    func cancelInstall() {
        installTask?.cancel()
        installTask = nil
        installGeneration += 1
        refreshStates()
    }

    // MARK: - Remove

    /// Never touches a user-supplied folder.
    func delete(_ model: SpeechModel) {
        if case .usingCustomFolder = state(for: model) { return }
        try? FileManager.default.removeItem(at: directory(for: model))
        refreshStates()
    }

    // MARK: - Selection

    func select(_ model: SpeechModel) {
        apply(SpeechModelSettings(selectedID: model.id, customPath: nil))
        syncVoiceTuning(for: model)
    }

    /// Validated before saving and refused with the missing filenames, so a near-miss set fails here rather than when someone speaks.
    @discardableResult
    func useCustomFolder(_ folder: URL, for model: SpeechModel) -> SpeechModelLocation.Verdict {
        let verdict = SpeechModelLocation.validate(folder, against: model)
        guard verdict == .usable else { return verdict }
        apply(SpeechModelSettings(selectedID: model.id, customPath: folder.path))
        syncVoiceTuning(for: model)
        return .usable
    }

    func clearCustomFolder(for model: SpeechModel) {
        apply(SpeechModelSettings(selectedID: model.id, customPath: nil))
    }

    private func apply(_ new: SpeechModelSettings) {
        settings = new
        try? store.save(new)
        refreshStates()
    }

    /// Keeps the Voice tab's `asrModel` agreeing with a selection made here.
    private func syncVoiceTuning(for model: SpeechModel) {
        let wanted: ASRModelChoice
        switch model.id {
        case SpeechModelCatalog.streamingEou.id: wanted = .eou
        case SpeechModelCatalog.streamingNemotron.id: wanted = .nemotron
        default: wanted = .parakeet
        }
        guard voiceTuning.asrModel != wanted else { return }
        // One key: rebuilding `VoiceTuningSettings` from a subset of fields reset every unnamed field to its default.
        try? AppSettings.shared.set(.asr, "asrModel", wanted.rawValue)
        voiceTuning = AppSettings.current
    }

    // MARK: - Disk

    static func bytesOnDisk(_ folder: URL) -> Int64 {
        guard let walker = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
        ) else { return 0 }

        var total: Int64 = 0
        for case let url as URL in walker {
            let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
            total += Int64(values?.totalFileAllocatedSize ?? values?.fileAllocatedSize ?? 0)
        }
        return total
    }

    static func describe(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
