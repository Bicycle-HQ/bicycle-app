import Foundation
import Testing
@testable import Base
@testable import Runtime

@Suite("Nemotron language settings")
struct NemotronLanguageSettingsTests {

    @Test("a fixed language persists through the voice settings document")
    func fixedLanguagePersists() throws {
        let settings = VoiceTuningSettings(
            firstChunkCharacters: 40,
            asrModel: .nemotron,
            nemotronLanguage: .englishUS
        )
        let restored = try JSONDecoder().decode(
            VoiceTuningSettings.self,
            from: JSONEncoder().encode(settings)
        )

        #expect(restored.nemotronLanguage == .englishUS)
        #expect(restored.nemotronLanguage.languageCode == "en-US")
        #expect(restored.nemotronLanguage.usesForcedPrefix)
    }

    @Test("the ASR settings domain preserves the chosen Nemotron language")
    func languageSurvivesASRConfigRoundTrip() {
        let config = ASRConfig(
            asrModel: .nemotron,
            nemotronLanguage: .japanese
        )
        let restored = ASRConfig(rows: config.rows)

        #expect(restored.nemotronLanguage == .japanese)
        #expect(restored.nemotronLanguage.languageCode == "ja-JP")
    }
}
