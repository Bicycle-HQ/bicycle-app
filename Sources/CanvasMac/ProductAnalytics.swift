import AppKit
import Base
import Foundation
import JournalKit
@preconcurrency import PostHog
import Runtime
import SettingsKit
import Synchronization
import TelemetryKit
import Work

/// PostHog product analytics: what people do, never what they say or write. The only file that imports PostHog.
/// No email, names, board content, paths or transcripts are sent. `AppSettings.telemetryEnabled` is read on every event.
/// Config: `POSTHOG_API_KEY`/`POSTHOG_HOST` from env, `.env`, then Info.plist. Debug builds send only with `POSTHOG_ENABLED=1`.
final class ProductAnalytics: ProductEventSink, Sendable {

    static let shared = ProductAnalytics()

    private struct Config: Sendable {
        let apiKey: String
        let host: String
    }

    #if DEBUG
    private static let isDebugBuild = true
    #else
    private static let isDebugBuild = false
    #endif

    private let config: Config?
    private let queue = DispatchQueue(label: "app.usebicycle.product-analytics", qos: .utility)
    private let isSetUp = Atomic<Bool>(false)
    private let setUpLock = Mutex<Bool>(false)
    private let activeSince = Mutex<Date?>(nil)
    private let deviceId: String
    private let build: String
    private let lastModelLabels = Mutex<[String: String]?>(nil)
    private let modelChangeGeneration = Atomic<Int>(0)

    private init() {
        config = Self.configuration()
        deviceId = Telemetry.shared.identity.deviceId
        build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
    }

    // MARK: - Config

    private static func configuration() -> Config? {
        let enabled = configured("POSTHOG_ENABLED")
        if enabled == "0" { return nil }
        if isDebugBuild && enabled != "1" { return nil }
        guard let apiKey = configured("POSTHOG_API_KEY") ?? plist("PostHogAPIKey") else { return nil }
        let host = configured("POSTHOG_HOST") ?? plist("PostHogHost") ?? "https://us.i.posthog.com"
        return Config(apiKey: apiKey, host: host)
    }

    private static func configured(_ key: String) -> String? {
        let process = ProcessInfo.processInfo.environment[key]
        let dotEnv = DotEnv.parse(at: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".env"))[key]
        let value = (process ?? dotEnv ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func plist(_ key: String) -> String? {
        let value = (Bundle.main.object(forInfoDictionaryKey: key) as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    /// Sent to Bicycle Cloud as `x-bicycle-distinct-id` so server `$ai_generation` events land on the same person.
    var distinctId: String {
        isSetUp.load(ordering: .acquiring) ? PostHogSDK.shared.getDistinctId() : deviceId
    }

    private var allowed: Bool { config != nil && AppSettings.telemetryEnabled }

    // MARK: - Lifetime

    @MainActor
    func start(model: AppModel, signedInUserID: String?) {
        guard config != nil else {
            Trace.line("product analytics off (debug build, POSTHOG_ENABLED=0 or no key)")
            return
        }
        ProductEvents.install(self)
        if AppSettings.telemetryEnabled { setUpIfNeeded() }
        if let signedInUserID { identify(signedInUserID) }
        observeActivity()
        if NSApp.isActive { activeSince.withLock { $0 = Date() } }

        let firstLaunch = !UserDefaults.standard.bool(forKey: "productAnalytics.launchedBefore")
        UserDefaults.standard.set(true, forKey: "productAnalytics.launchedBefore")
        let boards = model.boards
        let journal = model.journal
        let build = self.build
        let labels = Self.modelLabels()
        lastModelLabels.withLock { $0 = labels }
        let modelProperties = Self.modelProperties(labels)
        queue.async { [weak self] in
            let counts = Self.personCounts(boards: boards, journal: journal, build: build)
                .merging(modelProperties) { _, model in model }
            self?.send("app_opened", modelProperties.merging(["first_launch": .bool(firstLaunch)]) { _, new in new },
                       set: counts)
        }
        AppSettings.shared.onChange { [weak self] in self?.settingsChanged() }
        checkAgentSignIns()
    }

    @MainActor
    func startHeadless() {
        guard config != nil else {
            Trace.line("product analytics off (debug build, POSTHOG_ENABLED=0 or no key)")
            return
        }
        ProductEvents.install(self)
        if AppSettings.telemetryEnabled { setUpIfNeeded() }
    }

    /// Unsent events stay in the SDK's disk queue for the next launch.
    func shutdown(timeout: Duration = .milliseconds(500)) async {
        endActiveSession()
        ProductTurns.flushAll()
        guard config != nil else { return }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async { [weak self] in
                if self?.isSetUp.load(ordering: .acquiring) == true { PostHogSDK.shared.flush() }
                done.resume()
            }
        }
        if isSetUp.load(ordering: .acquiring) { try? await Task.sleep(for: timeout) }
    }

    /// Main thread only: its lifecycle integration registers app notifications.
    @MainActor
    private func setUpIfNeeded() {
        guard let config else { return }
        let first = setUpLock.withLock { done -> Bool in
            defer { done = true }
            return !done
        }
        guard first else { return }
        let posthog = PostHogConfig(projectToken: config.apiKey, host: config.host)
        posthog.captureApplicationLifecycleEvents = false
        posthog.captureScreenViews = false
        posthog.enableSwizzling = false
        posthog.capturePushNotificationOpened = false
        posthog.preloadFeatureFlags = false
        posthog.sendFeatureFlagEvent = false
        posthog.errorTrackingConfig.autoCapture = false
        posthog.personProfiles = .always
        posthog.bootstrap = PostHogBootstrapConfig(anonymousId: deviceId)
        posthog.reuseAnonymousId = true
        PostHogSDK.shared.setup(posthog)
        PostHogSDK.shared.register([
            "app_version": CanvasVersion.current,
            "build": build,
            "debug": Self.isDebugBuild,
            "device_id": deviceId,
        ])
        isSetUp.store(true, ordering: .releasing)
        Trace.line("product analytics on host=\(config.host)")
    }

    private func deliver(_ work: @escaping @Sendable () -> Void) {
        guard config != nil else { return }
        queue.async { [weak self] in
            guard let self, self.allowed else { return }
            if self.isSetUp.load(ordering: .acquiring) {
                work()
                return
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.setUpIfNeeded() }
                self.queue.async { work() }
            }
        }
    }

    // MARK: - Sending

    func capture(_ event: String, properties: [String: ProductEventValue]) {
        send(event, properties)
    }

    private func send(_ event: String, _ properties: [String: ProductEventValue],
                      set: [String: ProductEventValue] = [:]) {
        deliver {
            PostHogSDK.shared.capture(event, properties: Self.plain(properties),
                                      userProperties: set.isEmpty ? nil : Self.plain(set))
        }
    }

    private func setPersonProperties(_ set: [String: ProductEventValue]) {
        deliver { PostHogSDK.shared.setPersonProperties(userPropertiesToSet: Self.plain(set)) }
    }

    private static func plain(_ properties: [String: ProductEventValue]) -> [String: Any] {
        properties.mapValues { value -> Any in
            switch value {
            case let .string(text): text
            case let .int(number): number
            case let .double(number): number
            case let .bool(flag): flag
            case let .strings(list): list
            case let .json(text):
                (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])) ?? text
            }
        }
    }

    // MARK: - Identity

    func identify(_ userID: String) {
        deliver { PostHogSDK.shared.identify(userID) }
    }

    func signedIn(userID: String, method: String) {
        identify(userID)
        send("signed_in", ["method": .string(method)])
    }

    func signedOut() {
        deliver { PostHogSDK.shared.reset() }
    }

    // MARK: - Events the app layer fires

    func boardCreated(_ board: Board, source: String) {
        var properties: [String: ProductEventValue] = [
            "has_folder": .bool(!board.cwd.isEmpty),
            "source": .string(source),
        ]
        if !board.cwd.isEmpty { properties["folder_id"] = .string(Telemetry.shared.identity.hashRepo(board.cwd)) }
        send("board_created", properties)
    }

    func onboardingStepCompleted(_ step: String) {
        send("onboarding_step_completed", ["step": .string(step)])
    }

    func onboardingCompleted(agentsSignedIn: [String]) {
        send("onboarding_completed", [:], set: ["agents_signed_in": .strings(agentsSignedIn)])
    }

    // MARK: - The second guide tour

    // Tour events carry `tour_trace_id` (`GuideTourTrace`). Stop names and agent ids only, never words.

    func guideTourStarted(traceID: String, version: Int, agentsSignedIn: [String]) {
        send("guide_tour_started", ["tour_trace_id": .string(traceID), "tour_version": .int(version),
                                    "agents_signed_in": .strings(agentsSignedIn)])
    }

    func guideTourStopEntered(traceID: String, stop: String, msSinceStart: Int, resumed: Bool) {
        send("guide_tour_stop_entered", ["tour_trace_id": .string(traceID), "stop": .string(stop),
                                         "ms_since_tour_start": .int(msSinceStart), "resumed": .bool(resumed)])
    }

    func guideTourAgentSent(traceID: String, ok: Bool, agent: String) {
        send("guide_tour_agent_sent", ["tour_trace_id": .string(traceID), "ok": .bool(ok), "agent": .string(agent)])
    }

    func guideTourCompleted(traceID: String, lastStop: String, choice: String, msSinceStart: Int) {
        send("guide_tour_completed", ["tour_trace_id": .string(traceID), "last_stop": .string(lastStop),
                                      "choice": .string(choice), "ms_since_tour_start": .int(msSinceStart)])
    }

    func guideTourAbandoned(traceID: String, lastStop: String, reason: String, msSinceStart: Int) {
        send("guide_tour_abandoned", ["tour_trace_id": .string(traceID), "last_stop": .string(lastStop),
                                      "reason": .string(reason), "ms_since_tour_start": .int(msSinceStart)])
    }

    // MARK: - Active time

    private func observeActivity() {
        let center = NotificationCenter.default
        center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: nil) { [weak self] _ in
            self?.activeSince.withLock { since in if since == nil { since = Date() } }
        }
        for name in [NSApplication.didResignActiveNotification, NSApplication.didHideNotification] {
            center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in self?.endActiveSession() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: nil
        ) { [weak self] _ in self?.endActiveSession() }
    }

    private func endActiveSession() {
        guard let since = activeSince.withLock({ current -> Date? in
            defer { current = nil }
            return current
        }) else { return }
        let seconds = Int(Date().timeIntervalSince(since).rounded())
        guard seconds >= 1 else { return }
        send("app_active_session", ["active_seconds": .int(seconds)])
    }

    // MARK: - Person properties

    /// Never the `mcp list` CLIs.
    private static func personCounts(boards: [Board], journal: Journal?, build: String) -> [String: ProductEventValue] {
        let home = NSHomeDirectory()
        let servers: [(String, [String])] = [
            ("claude", ConnectedMCPServers.claudeNames(cwd: home)),
            ("codex", ConnectedMCPServers.codexNames()),
            ("cursor", ConnectedMCPServers.cursorNames(cwd: home)),
            ("opencode", ConnectedMCPServers.opencodeNames(cwd: home)),
            ("pi", ConnectedMCPServers.piNames(cwd: home)),
        ]
        var counts: [String: ProductEventValue] = [
            "boards_count": .int(boards.count),
            "folders_count": .int(Set(boards.map(\.cwd).filter { !$0.isEmpty }).count),
            "mcp_servers_count": .int(Set(servers.flatMap(\.1)).count),
            "telemetry_build": .string(build),
        ]
        for (harness, names) in servers { counts["mcp_servers_\(harness)"] = .int(names.count) }
        if let items = try? journal?.canvasObjectCount() { counts["canvas_items_count"] = .int(items) }
        return counts
    }

    // MARK: - Model choices

    /// Fixed labels only: never an endpoint URL, a typed model id or a key.
    private static let modelSettingNames = [
        "voice_route", "authoring_route", "decision_route", "tts_engine", "asr_engine",
        "echo_canceller", "knowledge_base_model",
    ]

    @MainActor
    private static func modelLabels() -> [String: String] {
        let settings = AppSettings.current
        let snapshot = AppSettings.snapshot
        let voice = ConversationRoute(snapshot)
        let tts = ttsLabel(settings.ttsEngine)
        let asr = asrLabel(settings.asrModel)
        let endpointLocal = voice == .ownEndpoint && isLoopback(settings.resolvedVoiceEndpointBaseURL)
        let local = endpointLocal || tts != "bicycle_cloud" || asr != "bicycle_cloud"
        return [
            "voice_route": routeLabel(voice.rawValue),
            "authoring_route": routeLabel(IslandRoute(snapshot).rawValue),
            "decision_route": routeLabel(DecisionRoute(snapshot).rawValue),
            "tts_engine": tts,
            "asr_engine": asr,
            "echo_canceller": settings.echoCanceller.rawValue,
            "knowledge_base_model": knowledgeBaseLabel(WorkingMemoryModelChoice(stored: settings.workingMemoryModel)),
            "voice_endpoint_local": endpointLocal ? "true" : "false",
            "uses_local_models": local ? "true" : "false",
        ]
    }

    private static func modelProperties(_ labels: [String: String]) -> [String: ProductEventValue] {
        labels.mapValues { value in
            switch value {
            case "true": .bool(true)
            case "false": .bool(false)
            default: .string(value)
            }
        }
    }

    private static func routeLabel(_ raw: String) -> String {
        switch raw {
        case "saralCloud": "bicycle_cloud"
        case "claudeAccount": "claude_account"
        case "chatGPTAccount": "chatgpt_account"
        case "openAIAPIKey": "openai_api_key"
        case "ownEndpoint": "own_endpoint"
        case "cursorAccount": "cursor_account"
        default: raw
        }
    }

    private static func ttsLabel(_ choice: TTSEngineChoice) -> String {
        switch choice {
        case .system: "apple"
        case .pocket: "pocket_tts"
        case .bicycle: "bicycle_cloud"
        }
    }

    private static func asrLabel(_ choice: ASRModelChoice) -> String {
        switch choice {
        case .eou: "fluid_eou"
        case .parakeet: "parakeet"
        case .nemotron: "nemotron"
        case .bicycleCloud: "bicycle_cloud"
        }
    }

    private static func knowledgeBaseLabel(_ choice: WorkingMemoryModelChoice) -> String {
        switch choice {
        case .boardAgent: "board_agent"
        case .claudeOpus: "claude_opus"
        case .gptSol: "gpt_sol"
        case .claudeSonnet55: "claude_sonnet_55"
        case .claudeSonnet: "claude_sonnet"
        case .claudeHaiku: "claude_haiku"
        case .gptTerra: "gpt_terra"
        case .custom: "custom"
        }
    }

    private static func isLoopback(_ url: String) -> Bool {
        guard let host = URL(string: url)?.host?.lowercased() else { return false }
        return host == "localhost" || host == "::1" || host.hasPrefix("127.")
    }

    /// Waits a second so a page that writes several rows sends one update.
    private func settingsChanged() {
        let generation = modelChangeGeneration.add(1, ordering: .relaxed).newValue
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.modelChangeGeneration.load(ordering: .relaxed) == generation else { return }
            let labels = MainActor.assumeIsolated { Self.modelLabels() }
            guard let previous = self.lastModelLabels.withLock({ last -> [String: String]? in
                defer { last = labels }
                return last
            }), previous != labels else { return }
            for name in Self.modelSettingNames where previous[name] != labels[name] {
                self.send("model_settings_changed", ["setting": .string(name),
                                                     "from": .string(previous[name] ?? ""),
                                                     "to": .string(labels[name] ?? "")])
            }
            self.setPersonProperties(Self.modelProperties(labels))
        }
    }

    /// Once a day, off the main thread and not on `queue`: the probes take seconds and the quit flush waits on `queue`.
    private func checkAgentSignIns() {
        let key = "productAnalytics.agentsCheckedAt"
        let last = UserDefaults.standard.double(forKey: key)
        guard Date().timeIntervalSince1970 - last > 24 * 3600 else { return }
        DispatchQueue.global(qos: .background).asyncAfter(deadline: .now() + 60) { [weak self] in
            guard let self, self.allowed else { return }
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: key)
            let signedIn = OnboardingAgent.all.compactMap { agent -> String? in
                guard let binary = AgentProbe.executable(agent.id),
                      AgentProbe.isSignedIn(agent.id, binary: binary) else { return nil }
                return agent.id.rawValue
            }
            self.setPersonProperties(["agents_signed_in": .strings(signedIn)])
        }
    }
}
