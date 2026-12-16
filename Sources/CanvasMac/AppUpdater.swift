import AppKit
import Base
import Sparkle

/// Not started under `swift run`: there is no bundle to replace and every check would error.
@MainActor
@Observable
final class AppUpdater {
    static let shared = AppUpdater()

    private(set) var availableVersion: String?

    @ObservationIgnored private let controller: SPUStandardUpdaterController?
    @ObservationIgnored private let delegate = Delegate()

    private init() {
        guard Bundle.main.bundleURL.pathExtension == "app" else {
            controller = nil
            Trace.line("updates: not inside an .app, Sparkle not started")
            return
        }
        #if DEBUG
        // A scenario run checks for no updates: Sparkle's window quit the app mid-scenario.
        if ScenarioLaunch.current != nil {
            controller = nil
            Trace.line("updates: scenario run, Sparkle not started")
            return
        }
        #endif
        // A skip lasts only until next launch, so the sidebar's Update button keeps reminding.
        UserDefaults.standard.removeObject(forKey: "SUSkippedVersion")
        let controller = SPUStandardUpdaterController(
            startingUpdater: true, updaterDelegate: delegate, userDriverDelegate: nil
        )
        self.controller = controller
        let updater = controller.updater
        Trace.line("updates: Sparkle started, feed \(updater.feedURL?.absoluteString ?? "none"), "
            + "automatic checks \(updater.automaticallyChecksForUpdates), "
            + "automatic install \(updater.automaticallyDownloadsUpdates)")
        delegate.onFound = { [weak self] version in self?.availableVersion = version }
        if updater.canCheckForUpdates { updater.checkForUpdatesInBackground() }
    }

    var isAvailable: Bool { controller != nil }

    func checkForUpdates() {
        Trace.line("updates: check requested from the menu")
        controller?.checkForUpdates(nil)
    }
}

/// Sparkle calls these off the main actor; hop back before touching state.
private final class Delegate: NSObject, SPUUpdaterDelegate, @unchecked Sendable {
    @MainActor var onFound: ((String?) -> Void)?

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        let version = item.displayVersionString
        Task { @MainActor in
            Trace.line("updates: found \(version)")
            self.onFound?(version)
        }
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        Task { @MainActor in self.onFound?(nil) }
    }
}
