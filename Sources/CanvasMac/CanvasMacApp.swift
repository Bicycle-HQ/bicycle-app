import AppKit
import SwiftUI
import Base
import Runtime
import Work

// `@main` is in `Entry.swift`: the headless `canvas flow` branch must run before `NSApplication` is touched.
struct CanvasMacApp: App {
    // On the delegate, not `@State`: `applicationShouldTerminate` must reach `model.outcomes`.
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("Bicycle", id: "main") {
            ContentView()
                .environment(delegate.model)
                .task { delegate.model.start() }
                // Speech models load at launch: a first run pays 107–158 s of ANE compilation, shown as progress here rather than on the first utterance.
                .task {
                    await delegate.model.voice.prepare()
                    // CoreML is still writing specialised packages; `LaunchGuard` counts from here.
                    delegate.model.scheduleLaunchSettled()
                }
                .background(MaximizeOnLaunch())
        }
        .defaultWindowPlacement { _, context in
            let visible = context.defaultDisplay.visibleRect
            return WindowPlacement(visible.origin, size: visible.size)
        }
        .commands {
            BoardCommands(model: delegate.model)
            CommandGroup(replacing: .appInfo) {
                Button("About Bicycle") { NSApp.orderFrontStandardAboutPanel(nil) }
                OpenAcknowledgementsButton()
            }
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { delegate.updater.checkForUpdates() }
                    .disabled(!delegate.updater.isAvailable)
            }
            CommandGroup(after: .toolbar) {
                Button("Reveal settings.json Backups…") { delegate.model.revealSettingsBackups() }
            }
        }

        Settings {
            SettingsView(
                manager: delegate.model.speechModels,
                onTTSVoiceChanged: { delegate.model.voice.reloadVoiceTuning() }
            ) {
                Task { await delegate.model.voice.reloadSelectedModel() }
                // Every cached tuning value, including `SessionManager.permissions`.
                delegate.model.reloadVoiceTuning()
            }
            // Settings views read `AppModel` from the environment, like the main window.
            .environment(delegate.model)
        }

        Window("Acknowledgements", id: "acknowledgements") {
            AcknowledgementsView()
        }
        .windowResizability(.contentSize)
    }
}

/// Menu items live outside the window's environment, so this needs its own view to reach `openWindow`.
private struct OpenAcknowledgementsButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Acknowledgements…") { openWindow(id: "acknowledgements") }
    }
}

/// `swift build` makes a bare executable, so the activation policy is set explicitly for the window to take focus.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// The permission-level migration runs first, so nothing starts with pre-migration modes.
    let model: AppModel = {
        // Stop children a crashed Canvas left running before starting any.
        ChildProcessLedger.reapOrphans()
        AppSettings.migratePermissionLevels()
        // Before any saved setting resolves an agent id.
        CustomAgentStore.reload()
        return AppModel()
    }()

    let updater = AppUpdater.shared

    /// Decided before the main window appears so the window can stay hidden behind it.
    private var showsOnboarding = false

    override init() {
        super.init()
        showsOnboarding = GuideTourV2.savedCheckpoint == nil
            && AppSettings.shouldShowOnboarding(boardsExist: model.hasOwnBoards)
        if showsOnboarding { MainWindowHold.begin() }
    }

    private var signalSources: [any DispatchSourceSignal] = []

    private nonisolated static let signalQueue = DispatchQueue(label: "canvas.signals")
    /// Touched only on `signalQueue`.
    private nonisolated(unsafe) static var signalsSeen = 0
    private nonisolated static let signalQuitDeadline: TimeInterval = 5

    /// The first signal quits normally; the next one, or the deadline, exits with 128 + the signal.
    private nonisolated static func signalReceived(_ sig: Int32, count: Int) {
        signalsSeen += max(1, count)
        let code = 128 + sig
        func stderr(_ text: String) { FileHandle.standardError.write(Data("[canvas] \(text)\n".utf8)) }
        if signalsSeen > 1 {
            stderr("signal \(sig) received again, exiting now")
            Trace.line("signal \(sig) received again, exiting now")
            exit(code)
        }
        stderr("signal \(sig) received, quitting (again to exit at once)")
        Trace.line("signal \(sig) received, quitting")
        DispatchQueue.main.async { NSApp.terminate(nil) }
        signalQueue.asyncAfter(deadline: .now() + signalQuitDeadline) {
            stderr("quit did not finish within \(Int(signalQuitDeadline)) s, exiting")
            Trace.line("signal quit did not finish within \(Int(signalQuitDeadline)) s, exiting")
            exit(code)
        }
    }

    /// Nonisolated so the handlers do not trap on a main-actor isolation check on `signalQueue`.
    private nonisolated static func makeSignalSources() -> [any DispatchSourceSignal] {
        [SIGTERM, SIGINT, SIGHUP].map { sig in
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: signalQueue)
            let handler: @Sendable () -> Void = { [weak source] in
                signalReceived(sig, count: Int(source?.data ?? 1))
            }
            source.setEventHandler(handler: handler)
            source.resume()
            return source
        }
    }

    /// Bounded: a stuck fact-store write may delay quitting, never hang it.
    private let terminationDrainTimeout: TimeInterval = 3.0

    private let devModeShortcut = DevModeShortcut()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        devModeShortcut.install()
        // Reading the store sets `BicycleCloudModels.current` before the first model call.
        _ = DevModeStore.shared.isOn
        BrowserTabPrefs.install()
        BicycleAccount.shared.start()
        RemoteAccess.shared.start(model: model)
        // A ChatGPT 401 refreshes and resends once; a second one, or a Claude 401, posts one notification.
        ChatGPTReconnectNotice.install()
        ChatGPTReconnectNotice.shared.post = { [weak model = self.model] label, detail in
            model?.manager.notifications.post(sessionLabel: label, kind: .error, detail: detail)
        }
        // Not sent signed out: Bicycle answers 401. Sign-in fetches it.
        if BicycleAuthorization.token != nil {
            Task { await BicycleVoiceCatalogue.refresh() }
        }
        // Local debug builds start in debug mode; release builds keep the user's choice.
        #if DEBUG
        try? AppSettings.shared.set(.app, "debugMode", true)
        DebugModeFlag.shared.isOn = true
        #endif
        // Mirrors debug mode into AppDataGuard, so the lookup agent reads Canvas's own folder only in debug mode.
        _ = DebugModeFlag.shared
        Telemetry.shared.start()
        ProductAnalytics.shared.start(model: model, signedInUserID: BicycleAccount.shared.session?.userID)
        MemoryMonitor.shared.start()
        // Signals run the normal shutdown on their own queue (a hung quit on `.main` swallowed every later ^C); a second signal or 5 s exits at once.
        // Built in a nonisolated function: a closure here inherits main-actor isolation and traps on `canvas.signals`.
        signalSources = Self.makeSignalSources()
        // Finder gives the app a bare PATH; read the login shell's once, off main.
        LoginShellPath.warm()
        BundledSkillInstaller.installAtLaunch()
        AppUsageStore.shared.refresh(reason: "launch")
        DispatchQueue.global(qos: .utility).async { PresentationSkillRegistry.shared.loadAtLaunch() }
        #if DEBUG
        if ScenarioLaunch.current != nil {
            ScenarioRunner.start(app: model)
            return
        }
        #endif
        if GuideTourV2.savedCheckpoint != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [model] in
                model.guideTourV2.resumeAtLaunch()
                model.endKnowledgeBaseLaunchHold()
            }
        } else if showsOnboarding {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [model] in
                OnboardingPanel.shared.show(app: model)
                model.endKnowledgeBaseLaunchHold()
            }
        } else {
            model.endKnowledgeBaseLaunchHold()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    #if DEBUG
    /// A quit the scenario runner did not ask for writes `case.json` and exits with failure, not 0.
    func applicationWillTerminate(_ notification: Notification) {
        ScenarioAudioDevices.restore()
        if let code = ScenarioRunner.quitBeforeEnd() { exit(code) }
        if let code = ScenarioRunner.exitCode { exit(code) }
    }
    #endif

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme?.lowercased() == SupabaseProject.callbackScheme {
            BicycleAccount.shared.handleCallback(url)
        }
    }

    /// Waits up to `terminationDrainTimeout` for pending fact writes. Unlanded facts are replayed next launch from cards with nil `factsRecordedAt`, so `.terminateNow` stays safe.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Each quit step on stderr, so a hung quit shows where.
        func step(_ text: String) { FileHandle.standardError.write(Data("[canvas] quit: \(text)\n".utf8)) }
        step("asked")
        // Clearing the marker stops a normal quit inside the settle window from discarding the next launch's model cache.
        model.noteCleanQuit()
        model.serveSupervisor.stopAll()
        ChildProcessLedger.stopRuns()
        BoardTerminals.shared.closeAll()
        step("children stopped; draining fact work")
        let drainedBeforeQuit = model.outcomes.drainFactWork(timeout: terminationDrainTimeout)
        if !drainedBeforeQuit {
            let message = "[canvas] fact-store write still pending after \(terminationDrainTimeout)s at quit; "
                + "it will be reconstructed from its outcome card on the next launch\n"
            FileHandle.standardError.write(Data(message.utf8))
        }
        model.guideTourV2.appWillQuit()
        // Bounded: a slow relay delays quitting by at most a second.
        step("flushing analytics and telemetry")
        Task { @MainActor in
            async let analytics: Void = ProductAnalytics.shared.shutdown()
            await Telemetry.shared.shutdown(timeout: .seconds(1))
            await analytics
            step("replying")
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
