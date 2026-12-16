import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Perceive

/// The app, the pipeline factory and the load check each built the recogniser with their own switch, and the
/// factory read the global settings for the recogniser even when it had been handed a tuning.
@Suite("Recogniser spec")
struct RecogniserSpecTests {

    @Test("the EOU recogniser takes chunk size and placement from the tuning it is given")
    func eouUsesInjectedTuning() {
        let tuning = VoiceTuningSettings(
            firstChunkCharacters: 40,
            asrModel: .eou,
            streamingChunkSize: .ms1280,
            asrPlacement: .scheduler
        )
        let spec = RecogniserSpec.resolve(tuning: tuning, nemotronCustomDirectory: nil)
        #expect(spec == .eou(chunkSize: .ms1280, placement: .scheduler))
    }

    @Test("the Nemotron recogniser takes chunk size, language, placement and model directory from its inputs")
    func nemotronUsesInjectedTuning() {
        let tuning = VoiceTuningSettings(
            firstChunkCharacters: 40,
            asrModel: .nemotron,
            nemotronChunkSize: .ms560,
            nemotronLanguage: .japanese,
            asrPlacement: .scheduler
        )
        let directory = URL(fileURLWithPath: "/tmp/nemotron", isDirectory: true)
        let spec = RecogniserSpec.resolve(tuning: tuning, nemotronCustomDirectory: directory)
        #expect(spec == .nemotron(
            customDirectory: directory, chunkSize: .ms560, language: .japanese, placement: .scheduler))
    }

    @Test("an explicit model overrides the tuning's model and keeps the tuning's parameters")
    func explicitModelOverridesTuningModel() {
        let tuning = VoiceTuningSettings(
            firstChunkCharacters: 40,
            asrModel: .parakeet,
            streamingChunkSize: .ms320,
            asrPlacement: .scheduler
        )
        #expect(RecogniserSpec.resolve(tuning: tuning, nemotronCustomDirectory: nil) == .parakeet)
        #expect(RecogniserSpec.resolve(model: .eou, tuning: tuning, nemotronCustomDirectory: nil)
            == .eou(chunkSize: .ms320, placement: .scheduler))
    }

    @Test("Bicycle Cloud resolves to the cloud recogniser and needs no model download")
    func bicycleCloudResolvesWithoutDownload() {
        let tuning = VoiceTuningSettings(firstChunkCharacters: 40, asrModel: .bicycleCloud)
        #expect(RecogniserSpec.resolve(tuning: tuning, nemotronCustomDirectory: nil) == .bicycleCloud)
        #expect(ASRModelChoice.bicycleCloud.requiresModelDownload == false)
        #expect(ASRModelChoice.eou.requiresModelDownload)
        #expect(ASRModelChoice.parakeet.requiresModelDownload)
        #expect(ASRModelChoice.nemotron.requiresModelDownload)
        #expect(ASRModelChoice.bicycleCloud.displayName == "Bicycle Cloud")
        #expect(ASRModelChoice.allCases.contains(.bicycleCloud))
    }

    @Test("Bicycle Cloud survives the settings rows and a settings file")
    func bicycleCloudRoundTripsThroughSettings() throws {
        let config = ASRConfig(rows: ["asrModel": "saralCloud"])
        #expect(config.asrModel == .bicycleCloud)
        #expect(ASRConfig(rows: config.rows).asrModel == .bicycleCloud)

        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("bicycle-asr-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try VoiceTuningStore(directory: dir).save(
            VoiceTuningSettings(firstChunkCharacters: 40, asrModel: .bicycleCloud))
        #expect(VoiceTuningStore(directory: dir).load().asrModel == .bicycleCloud)
    }
}
