import Base
import Runtime
import Stage

/// Shared by Settings and onboarding so the two never disagree about what a preset sets.
@MainActor
enum SettingsPresetApply {
    /// Then does what choosing each setting on its own page does: selects the recogniser and reloads the voice.
    static func apply(_ values: PresetControlledSettings, manager: SpeechModelManager,
                      onTTSVoiceChanged: () -> Void) {
        AppSettings.write(values.writes(over: AppSettings.snapshot))
        manager.refreshStates()
        switch values.recognition {
        case .bicycleCloud:
            manager.selectBicycleCloud()
        case .eou, .nemotron:
            let model = values.recognition == .eou ? SpeechModelCatalog.streamingEou
                : SpeechModelCatalog.streamingNemotron
            manager.select(model)
            switch manager.state(for: model) {
            case .notInstalled, .failed:
                if !manager.isInstalling { manager.install(model) }
            case .installing, .installed, .usingCustomFolder:
                break
            }
        default:
            break
        }
        onTTSVoiceChanged()
    }
}
