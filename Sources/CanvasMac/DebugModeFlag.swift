import Observation
import Work

/// `SettingsService` does not publish changes, so the Developer toggle writes here as well.
@MainActor
@Observable
final class DebugModeFlag {
    static let shared = DebugModeFlag()

    /// Mirrored into `AppDataGuard`, which keeps the lookup agent out of `~/.canvas-mac` unless debug mode is on.
    var isOn: Bool = AppSettings.current.debugMode {
        didSet { AppDataGuard.debugMode = isOn }
    }

    private init() { AppDataGuard.debugMode = isOn }
}
