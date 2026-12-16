import Foundation
import Testing
@testable import Stage

/// Choosing, locating and validating speech models.
struct SpeechModelTests {

    static func tempDirectory() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("speechmodels-\(UUID().uuidString)", isDirectory: true)
    }

    /// Builds a folder containing the named `.mlmodelc` bundles.
    @discardableResult
    static func modelFolder(containing bundles: [String]) throws -> URL {
        let dir = tempDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for bundle in bundles {
            try FileManager.default.createDirectory(
                at: dir.appendingPathComponent(bundle, isDirectory: true),
                withIntermediateDirectories: true
            )
        }
        return dir
    }

    /// A complete folder for the DEFAULT model (v3).
    static let completeSet = [
        "Preprocessor.mlmodelc", "Encoder.mlmodelc", "Decoder.mlmodelc", "JointDecisionv3.mlmodelc",
    ]

    // MARK: - Catalog

    /// Both variants FluidAudio actually supports, and no invented ones.
    @Test("the catalog offers exactly the variants the engine supports")
    func catalogMatchesTheEngine() {
        let ids = SpeechModelCatalog.all.map(\.id)
        #expect(ids == ["parakeet-v3", "parakeet-v2"], "v3 first: it is the default")
    }

    /// Defect 2a: the streaming EOU model has to be a first-class choice on the Models screen, with the same
    /// availability/size/download affordances as the batch variants — `selectable` is what the screen
    /// actually iterates now, and it has to include all three.
    @Test("the Models screen offers the streaming EOU model alongside the batch variants")
    func selectableIncludesStreamingEou() {
        let ids = SpeechModelCatalog.selectable.map(\.id)
        // 6219a71e added the streaming Nemotron model to the same screen.
        #expect(ids == ["parakeet-v3", "parakeet-v2", "parakeet-eou-160ms", "nemotron-multilingual-2240ms"])
    }

    @Test("every catalogued model can be described to a user without reading code")
    func catalogEntriesAreSelfDescribing() throws {
        for model in SpeechModelCatalog.selectable {
            #expect(!model.displayName.isEmpty)
            #expect(!model.summary.isEmpty, "\(model.id) needs a plain-language summary")
            let bytes = try #require(
                model.approximateBytes, "\(model.id) needs a real, measured size to show"
            )
            #expect(bytes > 100_000_000, "\(model.id) needs a real size to show")
        }
        let v3 = try #require(SpeechModelCatalog.all.first { $0.id == "parakeet-v3" })
        #expect(v3.isDefault, "v3 is the default")
        #expect(v3.languageCount > 1, "v3 is the multilingual one")

        let v2 = try #require(SpeechModelCatalog.all.first { $0.id == "parakeet-v2" })
        #expect(v2.languageCount == 1, "v2 is English-only")
    }

    // MARK: - Validating a folder the user points at

    @Test("a folder holding all four required bundles is accepted")
    func completeFolderIsUsable() throws {
        let dir = try Self.modelFolder(containing: Self.completeSet)
        defer { try? FileManager.default.removeItem(at: dir) }

        #expect(SpeechModelLocation.validate(dir, against: SpeechModelCatalog.default) == .usable)
    }

    /// The case this machine actually presented, and the reason Defect 1 existed: a validator that used ONE
    /// joint-bundle name for both batch variants necessarily gets one of them wrong, because FluidAudio
    /// itself (`ModelNames.ASR.getModelFileNames`) does not use the same name for both — v3 wants
    /// `JointDecisionv3.mlmodelc`, v2 wants `JointDecision.mlmodelc`.
    @Test("v2's joint bundle name does not satisfy v3, and the message names what is missing")
    func folderMissingOneBundleIsRefusedByName() throws {
        let dir = try Self.modelFolder(containing: [
            "Preprocessor.mlmodelc", "Encoder.mlmodelc", "Decoder.mlmodelc",
            "JointDecision.mlmodelc",  // v2's name, not v3's
        ])
        defer { try? FileManager.default.removeItem(at: dir) }

        let verdict = SpeechModelLocation.validate(dir, against: SpeechModelCatalog.default)
        guard case let .missingBundles(missing) = verdict else {
            Issue.record("a three-of-four folder must be refused; got \(verdict)")
            return
        }
        #expect(missing == ["JointDecisionv3.mlmodelc"],
                "the message has to name what is missing, not just say it did not work")
    }

    @Test("a real v3 install — JointDecisionv3.mlmodelc, not JointDecision.mlmodelc — validates")
    func realV3InstallValidates() throws {
        let dir = try Self.modelFolder(containing: [
            "Preprocessor.mlmodelc", "Encoder.mlmodelc", "Decoder.mlmodelc", "JointDecisionv3.mlmodelc",
        ])
        defer { try? FileManager.default.removeItem(at: dir) }

        let v3 = try #require(SpeechModelCatalog.all.first { $0.id == "parakeet-v3" })
        #expect(SpeechModelLocation.validate(dir, against: v3) == .usable)
    }

    /// The mirror image: a real v2 install, whose joint bundle genuinely is `JointDecision.mlmodelc`, must
    /// validate against v2 — and must NOT be satisfied by v3's name, which v2's engine call never asks for.
    @Test("a real v2 install validates, and v3's joint bundle name does not satisfy it")
    func realV2InstallValidates() throws {
        let dir = try Self.modelFolder(containing: [
            "Preprocessor.mlmodelc", "Encoder.mlmodelc", "Decoder.mlmodelc", "JointDecision.mlmodelc",
        ])
        defer { try? FileManager.default.removeItem(at: dir) }

        let v2 = try #require(SpeechModelCatalog.all.first { $0.id == "parakeet-v2" })
        #expect(SpeechModelLocation.validate(dir, against: v2) == .usable)

        let wrongDir = try Self.modelFolder(containing: [
            "Preprocessor.mlmodelc", "Encoder.mlmodelc", "Decoder.mlmodelc", "JointDecisionv3.mlmodelc",
        ])
        defer { try? FileManager.default.removeItem(at: wrongDir) }
        guard case let .missingBundles(missing) = SpeechModelLocation.validate(wrongDir, against: v2) else {
            Issue.record("v3's joint bundle name must not satisfy v2")
            return
        }
        #expect(missing == ["JointDecision.mlmodelc"])
    }

    @Test("a folder with nothing in it is refused")
    func emptyFolderIsRefused() throws {
        let dir = try Self.modelFolder(containing: [])
        defer { try? FileManager.default.removeItem(at: dir) }

        guard case let .missingBundles(missing) = SpeechModelLocation.validate(dir, against: SpeechModelCatalog.default) else {
            Issue.record("an empty folder must be refused")
            return
        }
        #expect(missing.count == 4)
    }

    @Test("a path that does not exist is refused as absent rather than as incomplete")
    func absentPathIsItsOwnVerdict() {
        let missing = Self.tempDirectory()
        #expect(SpeechModelLocation.validate(missing, against: SpeechModelCatalog.default) == .noSuchFolder,
                "'that folder is not there' and 'that folder is wrong' are different problems")
    }

    /// A compiled CoreML model is a DIRECTORY.
    @Test("a plain file standing in for a model bundle does not count")
    func plainFilesAreNotBundles() throws {
        let dir = Self.tempDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for bundle in Self.completeSet {
            try Data("not a bundle".utf8).write(to: dir.appendingPathComponent(bundle))
        }

        guard case let .missingBundles(missing) = SpeechModelLocation.validate(dir, against: SpeechModelCatalog.default) else {
            Issue.record("files are not bundles and must be refused")
            return
        }
        #expect(missing.count == 4)
    }

    // MARK: - The streaming EOU model

    /// The near-miss this task exists to prevent: the streaming model's joint file is
    /// `joint_decision.mlmodelc` (snake_case), where the batch model's is `JointDecision.mlmodelc`.
    @Test("the streaming EOU model is refused a batch-model folder, by name")
    func streamingEouRejectsBatchFolder() throws {
        // Exactly what a parakeet-tdt-0.6b-v3 folder contains.
        let dir = try Self.modelFolder(containing: [
            "Preprocessor.mlmodelc", "Encoder.mlmodelc",
            "Decoder.mlmodelc", "JointDecisionv3.mlmodelc",
        ])
        defer { try? FileManager.default.removeItem(at: dir) }

        let verdict = SpeechModelLocation.validate(dir, against: SpeechModelCatalog.streamingEou)

        guard case let .missingBundles(missing) = verdict else {
            Issue.record("expected .missingBundles, got \(String(describing: verdict))")
            return
        }
        #expect(missing.contains("streaming_encoder.mlmodelc"))
        #expect(missing.contains("joint_decision.mlmodelc"))
        #expect(missing.contains("vocab.json"))
    }

    /// `vocab.json` is a FILE, not a compiled `.mlmodelc` DIRECTORY.
    @Test("a real streaming EOU folder validates")
    func streamingEouAcceptsItsOwnFolder() throws {
        let dir = try Self.modelFolder(containing: [
            "streaming_encoder.mlmodelc", "decoder.mlmodelc", "joint_decision.mlmodelc",
        ])
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("{}".utf8).write(to: dir.appendingPathComponent("vocab.json"))

        #expect(SpeechModelLocation.validate(dir, against: SpeechModelCatalog.streamingEou) == .usable)
    }

    /// The shape check is shared logic, and `plainFilesAreNotBundles` above only exercises it in the "file
    /// standing in for a directory" direction — the only direction that can happen to the batch model, since
    /// all four of its entries are `.mlmodelc`.
    @Test("the EOU model rejects a bundle in the wrong shape, in either direction")
    func streamingEouRejectsWrongShapes() throws {
        let dir = Self.tempDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Wrong: a file standing in for a compiled bundle.
        try Data("not a bundle".utf8).write(to: dir.appendingPathComponent("streaming_encoder.mlmodelc"))
        // Right, for contrast — these two must NOT show up as missing.
        for correct in ["decoder.mlmodelc", "joint_decision.mlmodelc"] {
            try FileManager.default.createDirectory(
                at: dir.appendingPathComponent(correct, isDirectory: true), withIntermediateDirectories: true
            )
        }
        // Wrong: a directory standing in for the plain vocab file.
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent("vocab.json", isDirectory: true), withIntermediateDirectories: true
        )

        let verdict = SpeechModelLocation.validate(dir, against: SpeechModelCatalog.streamingEou)
        guard case let .missingBundles(missing) = verdict else {
            Issue.record("wrong-shaped bundles must be refused, got \(String(describing: verdict))")
            return
        }
        #expect(Set(missing) == Set(["streaming_encoder.mlmodelc", "vocab.json"]))
    }

    // MARK: - Persisted selection

    @Test("a chosen model survives a relaunch")
    func selectionIsDurable() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SpeechModelSettingsStore(directory: dir)

        try store.save(SpeechModelSettings(selectedID: "parakeet-v2", customPath: nil))

        // A separate instance stands in for the next launch.
        let reloaded = SpeechModelSettingsStore(directory: dir).load()
        #expect(reloaded.selectedID == "parakeet-v2")
    }

    @Test("with nothing saved the default model is selected")
    func defaultsWhenNothingSaved() {
        let settings = SpeechModelSettingsStore(directory: Self.tempDirectory()).load()
        #expect(settings.selectedID == "parakeet-v3", "the multilingual default")
        #expect(settings.customPath == nil)
    }

    @Test("a saved selection the catalog no longer offers falls back to the default")
    func unknownSavedSelectionFallsBack() throws {
        let dir = Self.tempDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SpeechModelSettingsStore(directory: dir)
        try store.save(SpeechModelSettings(selectedID: "whisper-tiny-from-a-future-version", customPath: nil))

        #expect(store.load().resolvedModel.id == "parakeet-v3")
    }

    /// A custom path is only honoured while it still validates.
    @Test("a custom path that no longer validates is reported, not silently used")
    func staleCustomPathIsReported() throws {
        let dir = Self.tempDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let gone = Self.tempDirectory().path
        let settings = SpeechModelSettings(selectedID: "parakeet-v3", customPath: gone)

        #expect(settings.customPathProblem == .noSuchFolder,
                "the screen has to be able to say why the chosen folder stopped working")
    }
}
