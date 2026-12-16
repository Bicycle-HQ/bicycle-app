import Base
import Foundation

@MainActor
package protocol CompletionDetecting: AnyObject {
    func setCompletionDetection(_ enabled: Bool)
}

extension SessionManager: CompletionDetecting {}

@MainActor
package final class CompletionDetectionToggle {
    package enum InstallChoice: Sendable, Equatable {
        case automatic
        case manual
        case cancel
    }

    private let target: any CompletionDetecting
    private let defaults: UserDefaults

    package init(target: any CompletionDetecting, defaults: UserDefaults = .standard) {
        self.target = target
        self.defaults = defaults
    }

    /// Turning this off removes our hook from settings.json and stops the watcher.
    package func set(_ enabled: Bool,
                     confirm: () -> InstallChoice,
                     prepareManualInstall: () -> Void) {
        // Ask once: a concurrent write to ~/.claude/settings.json can be lost (~1% under contention); the manual route avoids it.
        if enabled, !hasAcceptedAutomaticInstall,
           !confirmAutomaticInstall(confirm: confirm, prepareManualInstall: prepareManualInstall) { return }
        target.setCompletionDetection(enabled)
    }

    package var hasAcceptedAutomaticInstall: Bool {
        get { defaults.bool(forKey: "acceptedAutomaticHookInstall") }
        set { defaults.set(newValue, forKey: "acceptedAutomaticHookInstall") }
    }

    private func confirmAutomaticInstall(confirm: () -> InstallChoice,
                                         prepareManualInstall: () -> Void) -> Bool {
        switch confirm() {
        case .automatic:
            hasAcceptedAutomaticInstall = true
            return true
        case .manual:
            prepareManualInstall()
            return false
        case .cancel:
            return false
        }
    }
}
