import AVFoundation
import Base
import Decide
import FluidAudio
import Foundation
import Observation
import Runtime
import Stage
import UserNotifications
import Work

/// Three stops in order — mode, agents, first board.
@MainActor
@Observable
final class OnboardingFlow {
    enum Step: String, CaseIterable {
        case mode, agents, board

        var signName: String {
            switch self {
            case .mode: "Mode"
            case .agents: "Agents"
            case .board: "First board"
            }
        }
    }

    /// A mix of Fast and Local is set in Settings, not here.
    enum Mode { case fast, local }

    let app: AppModel
    var speech: SpeechModelManager { app.speechModels }
    var onFinish: () -> Void = {}
    let voice = OnboardingVoice()

    // MARK: - Where the pelican is

    private(set) var index = 0
    var mode: Mode = .fast

    init(app: AppModel) {
        self.app = app
    }

    let steps: [Step] = Step.allCases

    var current: Step { steps[min(index, steps.count - 1)] }

    var canContinue: Bool {
        switch current {
        case .agents: auth.values.contains(.signedIn)
        // Local needs listening, voice and thinking models chosen; nothing is preselected.
        case .mode: mode == .local ? localChoicesMade : (BicycleAccount.shared.isSignedIn || !bicycle.busy)
        case .board: !openingBoard && (mode == .fast || localSetup.isReady)
        }
    }

    var primaryTitle: String {
        switch current {
        case .board: tourSelected ? "Start tour" : chosenSession == nil ? "Open board" : "Continue session"
        case .mode where mode == .fast && !BicycleAccount.shared.isSignedIn: "Sign in and continue"
        // Local's button says what it does.
        case .mode where mode == .local: localChoicesMade ? "Download and continue" : "Choose models"
        default: "Continue"
        }
    }

    func next() {
        guard canContinue else { return }
        if current == .mode, mode == .fast, !BicycleAccount.shared.isSignedIn {
            signInWithGoogle()
            return
        }
        if current == .board, tourSelected {
            takeTour()
            return
        }
        ProductAnalytics.shared.onboardingStepCompleted(current.rawValue)
        leave(current)
        if current == .board {
            openBoard()
            return
        }
        index = min(index + 1, steps.count - 1)
        arrive(current)
    }

    func back() {
        guard index > 0 else { return }
        leave(current, forward: false)
        index -= 1
        arrive(current)
    }

    // MARK: - Arriving at and leaving a stop

    private func arrive(_ step: Step) {
        speakLine(for: step)
        switch step {
        case .agents:
            if installs.isEmpty {
                Task {
                    await detectAgents()
                    guard current == .agents else { return }
                    if installedAgents.isEmpty { voice.append(.agentsNone, screen: Step.agents.rawValue) }
                    agentsChanged()
                }
            } else {
                checkSignIns()
                agentsChanged()
            }
            for agent in installedAgents where auth[agent.id] == .waiting { pollSignIn(agent, checkFirst: true) }
        case .board:
            if sessions.byAgent == nil { Task { await loadRecentSessions() } }
        case .mode:
            // Read before any preset clears the saved model, so an endpoint set up before onboarding is offered again.
            keepSavedEndpoint()
            if !scanning, localModels.isEmpty { Task { await scanLocalModels() } }
        }
    }

    func chooseMode(_ value: Mode) {
        guard mode != value else { return }
        mode = value
        guard value == .local, current == .mode else { return }
        voice.append(.modeChooseModels, screen: Step.mode.rawValue)
        if noModelFound { voice.append(.modeNoModel, screen: Step.mode.rawValue) }
    }

    /// One-off work in flight (a download, a scan) is left to finish.
    func stop() {
        voice.stop()
        pocketWatch?.cancel()
        pocketWatch = nil
        for task in pollTasks.values { task.cancel() }
        pollTasks = [:]
    }

    private func leave(_ step: Step, forward: Bool = true) {
        voice.stop()
        switch step {
        case .agents:
            for task in pollTasks.values { task.cancel() }
            pollTasks = [:]
        case .mode:
            if forward { applyMode() }
        case .board:
            break
        }
    }

    // MARK: - What each stop says

    private func speakLine(for step: Step) {
        let lines: [OnboardingVoice.Line] = switch step {
        case .agents: [.agentsChecking]
        case .mode: [.modeAsk, .modeFast, .modeLocal, .modeSettings]
        case .board:
            [.boardChoose] + (mode == .local && !localSetup.isReady ? [.boardDownloading] : [])
        }
        voice.speak(lines, screen: step.rawValue)
    }

    // MARK: - Log lines under a list

    private(set) var logs: [Step: String] = [:]

    func log(_ step: Step, _ line: String) {
        logs[step, default: ""] += line + "\n"
    }

    // MARK: - Agents

    private(set) var installs: [HarnessID: AgentInstallState] = [:]

    var agentsTouched = false
    @ObservationIgnored private var agentsFoundSaid = false
    @ObservationIgnored private var agentsSignInSaid = false

    /// Once an agent is signed in, "Found them" plays and the stop moves on, unless the person clicked first.
    private func agentsChanged() {
        guard current == .agents else { return }
        if !signedInAgents.isEmpty {
            guard !agentsFoundSaid else { return }
            agentsFoundSaid = true
            voice.append(.agentsFound, screen: Step.agents.rawValue)
            let hasClip = OnboardingVoice.hasClip(.agentsFound)
            Task { [weak self] in
                let started = Date()
                if hasClip {
                    while let self, self.voice.playingID != OnboardingVoice.Line.agentsFound.id,
                          Date().timeIntervalSince(started) < 8 {
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                    while let self, self.voice.isSpeaking, Date().timeIntervalSince(started) < 15 {
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                } else {
                    try? await Task.sleep(for: .seconds(1.5))
                }
                guard let self, self.current == .agents else { return }
                guard !self.agentsTouched else {
                    Trace.line("onboarding agents found: no auto-advance, the person clicked on the stop")
                    return
                }
                Trace.line("onboarding agents found: auto-advance to mode clip=\(hasClip)")
                self.next()
            }
        } else if !installedAgents.isEmpty, !agentsSignInSaid,
                  !installedAgents.contains(where: { auth[$0.id] == .checking || auth[$0.id] == nil }) {
            agentsSignInSaid = true
            voice.append(.agentsSignin, screen: Step.agents.rawValue)
        }
    }

    func manualInstallOpened() {
        agentsTouched = true
        voice.append(.agentsManual, screen: Step.agents.rawValue)
    }

    func detectAgents(reporting: Bool = false) async {
        let before = installs
        for agent in OnboardingAgent.all where installs[agent.id] == nil { installs[agent.id] = .checking }
        let found = await OffPool.run {
            (OnboardingAgent.all.map { ($0.id, AgentProbe.executable($0.id)) }, AgentProbe.npmAvailable())
        }
        var newlyFound: [String] = []
        for (id, path) in found.0 {
            guard let agent = OnboardingAgent.all.first(where: { $0.id == id }) else { continue }
            if installs[id] == .installing { continue }
            if let path {
                if before[id]?.isInstalled != true { newlyFound.append(agent.name) }
                installs[id] = .installed(path: path)
            } else if agent.needsNode && !found.1 {
                installs[id] = .needsNode
            } else if case .failed = installs[id] {
                continue
            } else {
                installs[id] = .missing
            }
        }
        if reporting {
            agentsTouched = true
            log(.agents, "$ which claude codex opencode pi")
            if newlyFound.isEmpty { log(.agents, "nothing new found") }
            for name in newlyFound { log(.agents, "✓ found \(name)") }
        }
        checkSignIns()
    }

    func install(_ agent: OnboardingAgent) {
        agentsTouched = true
        installs[agent.id] = .installing
        log(.agents, "$ " + agent.installCommand)
        let command = agent.installCommand
        Task {
            let failure = await OffPool.run {
                AgentProbe.install(command) { line in
                    guard !line.isEmpty else { return }
                    Task { @MainActor [weak self] in self?.log(.agents, "  " + line) }
                }
            }
            let path = await OffPool.run { AgentProbe.executable(agent.id) }
            if let path {
                installs[agent.id] = .installed(path: path)
                log(.agents, "✓ \(agent.name) found at \(Self.tilde(path))")
                checkSignIns()
            } else {
                let reason = failure ?? "Installed, but Bicycle cannot find \(agent.name) yet. Try Check again."
                installs[agent.id] = .failed(reason)
                log(.agents, "✗ " + reason)
            }
        }
    }

    // MARK: - Agent sign-in

    private(set) var auth: [HarnessID: AgentAuthState] = [:]
    private var pollTasks: [HarnessID: Task<Void, Never>] = [:]

    var installedAgents: [OnboardingAgent] {
        OnboardingAgent.all.filter { installs[$0.id]?.isInstalled == true }
    }

    var signedInAgents: [OnboardingAgent] {
        installedAgents.filter { auth[$0.id] == .signedIn }
    }

    private func path(of agent: OnboardingAgent) -> String? {
        if case let .installed(path) = installs[agent.id] { return path }
        return nil
    }

    private func checkSignIns() {
        for agent in installedAgents where auth[agent.id] != .signedIn && auth[agent.id] != .checking
            && auth[agent.id] != .waiting {
            guard let binary = path(of: agent) else { continue }
            auth[agent.id] = .checking
            log(.agents, "$ " + Self.statusCommand(agent.id))
            Task {
                let signedIn = await OffPool.run { AgentProbe.isSignedIn(agent.id, binary: binary) }
                guard auth[agent.id] == .checking else { return }
                auth[agent.id] = signedIn ? .signedIn : .signedOut
                log(.agents, signedIn ? "✓ \(agent.name): signed in" : "✗ \(agent.name): not signed in")
                agentsChanged()
            }
        }
    }

    func signIn(_ agent: OnboardingAgent) {
        agentsTouched = true
        guard let binary = path(of: agent) else { return }
        do {
            try AgentProbe.openLogin(for: agent, binary: binary)
        } catch {
            log(.agents, "✗ could not open Terminal: \(error.localizedDescription)")
            return
        }
        auth[agent.id] = .waiting
        log(.agents, "$ " + Self.loginCommand(agent.id) + "\n→ opened \(agent.name) sign-in in Terminal")
        pollSignIn(agent)
    }

    private func pollSignIn(_ agent: OnboardingAgent, checkFirst: Bool = false) {
        guard let binary = path(of: agent) else { return }
        pollTasks[agent.id]?.cancel()
        pollTasks[agent.id] = Task { [weak self] in
            var waits = !checkFirst
            while !Task.isCancelled {
                if waits { try? await Task.sleep(for: .seconds(3)) }
                waits = true
                guard let self else { return }
                guard !Task.isCancelled, self.current == .agents, self.auth[agent.id] == .waiting else { return }
                let signedIn = await OffPool.run { AgentProbe.isSignedIn(agent.id, binary: binary) }
                if signedIn, self.auth[agent.id] == .waiting {
                    self.auth[agent.id] = .signedIn
                    self.log(.agents, "✓ \(agent.name): signed in")
                    self.agentsChanged()
                    return
                }
            }
        }
    }

    static func statusCommand(_ id: HarnessID) -> String {
        switch id {
        case .claude: "claude auth status"
        case .codex: "codex login status"
        case .opencode: "opencode auth list"
        default: "pi auth check"
        }
    }

    static func loginCommand(_ id: HarnessID) -> String {
        switch id {
        case .claude: "claude auth login"
        case .codex: "codex login"
        case .opencode: "opencode auth login"
        default: "pi /login"
        }
    }


    // MARK: - Mode

    /// Local is the Private preset with the chosen models over it, so Settings may show Custom.
    var modeSettings: PresetControlledSettings? {
        switch mode {
        case .fast: return SettingsPreset.fastest.values
        case .local:
            guard var values = SettingsPreset.private.values, let chosenListening, let chosenVoice else { return nil }
            values.recognition = chosenListening
            values.voiceEngine = chosenVoice
            return values
        }
    }

    /// Never through `requireSignIn`: the Mode stop signs in inline, so no second sign-in window opens.
    private func applyMode() {
        guard let values = modeSettings else { return }
        SettingsPresetApply.apply(values, manager: speech) { [app] in app.voice.reloadVoiceTuning() }
        if mode == .local {
            useChosenModel()
            startLocalSetup()
        }
    }

    let bicycle = BicycleSignInModel()
    var showsEmailSignIn = false
    @ObservationIgnored private var signInWatch: Task<Void, Never>?

    func signInWithGoogle() {
        bicycle.google()
        watchSignIn()
    }

    func switchAccount() {
        showsEmailSignIn = false
        Task {
            await BicycleAccount.shared.signOut()
            signInWithGoogle()
        }
    }

    func verifyEmailCode() {
        bicycle.verify()
        watchSignIn()
    }

    /// No second click after signing in.
    private func watchSignIn() {
        signInWatch?.cancel()
        signInWatch = Task { [weak self] in
            let started = Date()
            while !Task.isCancelled, Date().timeIntervalSince(started) < 900 {
                try? await Task.sleep(for: .milliseconds(400))
                guard let self, self.current == .mode, self.mode == .fast else { return }
                if BicycleAccount.shared.isSignedIn {
                    Trace.line("onboarding mode: signed in to Bicycle Cloud, moving on")
                    self.next()
                    return
                }
            }
        }
    }

    // MARK: - Local: the background downloads

    struct LocalSetup {
        var listening: Double
        var voice: Double
        var failure: String?
        var downloading: String

        var isReady: Bool { listening >= 1 && voice >= 1 }
        var fraction: Double { (listening + voice) / 2 }
    }

    // MARK: - Local: the models chosen on the Mode stop

    struct LocalChoice<Value: Hashable>: Identifiable {
        let value: Value
        let name: String
        let detail: String
        var id: Value { value }
    }

    /// Must match `SettingsConversationView.chooseRecognition`.
    static let listeningChoices: [ASRModelChoice] = [.nemotron, .eou]
    static let voiceChoices: [TTSEngineChoice] = [.pocket, .system]

    var chosenListening: ASRModelChoice?
    private(set) var localDownloadsStarted = false
    var chosenVoice: TTSEngineChoice?

    var localChoicesMade: Bool { chosenListening != nil && chosenVoice != nil && chosenModel != nil }

    static func speechModel(for choice: ASRModelChoice) -> SpeechModel? {
        switch choice {
        case .nemotron: SpeechModelCatalog.streamingNemotron
        case .eou: SpeechModelCatalog.streamingEou
        case .parakeet, .bicycleCloud: nil
        }
    }

    static func listeningName(_ choice: ASRModelChoice) -> String {
        switch choice {
        case .nemotron: "Nemotron 3.5"
        case .eou: "English EOU"
        case .parakeet: "Parakeet"
        case .bicycleCloud: "Bicycle Cloud"
        }
    }

    static func voiceName(_ choice: TTSEngineChoice) -> String {
        switch choice {
        case .pocket: "Pocket TTS"
        case .system: "Apple voice"
        case .bicycle: "Bicycle Cloud"
        }
    }

    var listeningOptions: [LocalChoice<ASRModelChoice>] {
        Self.listeningChoices.compactMap { choice in
            guard let model = Self.speechModel(for: choice) else { return nil }
            let onMac: Bool = switch speech.state(for: model) {
            case .installed, .usingCustomFolder: true
            default: false
            }
            return LocalChoice(value: choice, name: Self.listeningName(choice),
                               detail: model.settingsLabel + " · "
                                + (onMac ? "already on this Mac" : model.approximateSizeDescription + " download"))
        }
    }

    var voiceOptions: [LocalChoice<TTSEngineChoice>] {
        Self.voiceChoices.map { choice in
            let detail = switch choice {
            case .pocket: "Natural · " + (pocket.isComplete ? "already on this Mac"
                : ByteCountFormatter.string(fromByteCount: Self.pocketBytes, countStyle: .file) + " download")
            case .system: "Instant · no download"
            case .bicycle: ""
            }
            return LocalChoice(value: choice, name: Self.voiceName(choice), detail: detail)
        }
    }

    var localSetup: LocalSetup {
        var listening: Double = 1
        var failure: String?
        var names: [String] = []
        if let chosenListening, let model = Self.speechModel(for: chosenListening) {
            let name = Self.listeningName(chosenListening)
            switch speech.state(for: model) {
            case .installed, .usingCustomFolder: listening = 1
            case let .installing(fraction, _):
                listening = fraction
                names.append(name)
            case let .failed(message):
                listening = 0
                failure = "\(name) did not download: \(message)"
            case .notInstalled:
                listening = 0
                names.append(name)
            }
        }
        var voice: Double = 1
        if chosenVoice == .pocket {
            voice = pocket.isComplete && !pocketDownloading ? 1
                : min(Double(pocket.bytes) / Double(Self.pocketBytes), 0.99)
            if voice < 1 { names.append(Self.voiceName(.pocket)) }
            if pocketFailed { failure = failure ?? "Pocket TTS did not download." }
        }
        return LocalSetup(listening: listening, voice: voice, failure: failure,
                          downloading: names.joined(separator: " and "))
    }

    /// `SettingsPresetApply` already started the listening model's download; this starts Pocket TTS's.
    private func startLocalSetup() {
        localDownloadsStarted = true
        Trace.line("onboarding local setup: started listening=\(chosenListening?.rawValue ?? "-")"
                   + " voice=\(chosenVoice?.rawValue ?? "-") thinking=\(chosenModel?.detail ?? "-")")
        if chosenVoice == .pocket { downloadPocket() }
    }

    func retryLocalSetup() {
        if let chosenListening, let model = Self.speechModel(for: chosenListening),
           case .failed = speech.state(for: model), !speech.isInstalling {
            speech.install(model)
        }
        if pocketFailed, chosenVoice == .pocket { downloadPocket() }
    }

    // MARK: - Voice

    /// Measured on-disk size: FluidAudio reports no progress, so the bar is bytes on disk against this.
    private static let pocketBytes: Int64 = 939_000_000

    private(set) var pocket = PocketTTSCache.inspection()
    private(set) var pocketDownloading = false
    private(set) var pocketFailed = false
    @ObservationIgnored private var pocketWatch: Task<Void, Never>?

    private func downloadPocket() {
        pocket = PocketTTSCache.inspection()
        guard !pocketDownloading, !pocket.isComplete else { return }
        pocketDownloading = true
        pocketFailed = false
        pocketWatch?.cancel()
        pocketWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.pocketDownloading else { return }
                self.pocket = PocketTTSCache.inspection()
            }
        }
        let settings = AppSettings.current
        let voice = PocketTTSVoice.resolve(settings.ttsVoice)
        let placement = settings.ttsPlacement.fluidPlacement
        Task {
            do {
                let manager = PocketTtsManager(defaultVoice: voice, placement: placement)
                try await manager.initialize()
                Trace.line("onboarding local setup: Pocket TTS ready")
            } catch {
                pocketFailed = true
                Trace.line("onboarding local setup: Pocket TTS failed: \(error.localizedDescription)")
            }
            pocketDownloading = false
            pocketWatch?.cancel()
            pocketWatch = nil
            pocket = PocketTTSCache.inspection()
            app.voice.reloadVoiceTuning()
        }
    }

    // MARK: - Thinking

    private(set) var localModels: [LocalModel] = []
    private(set) var scanning = false
    private(set) var chosenModelID: String?
    var endpointURL = ""
    var endpointModel = ""
    var endpointKey = ""
    private(set) var testingEndpoint = false
    private(set) var endpointResult: LocalThinking.TestResult?
    private(set) var endpointError: String?
    private(set) var customEndpoint: LocalModel?
    /// Kept in memory only. Never logged.
    @ObservationIgnored private var customEndpointKey = ""
    static let customID = "custom"

    var chosenModel: LocalModel? {
        chosenModelID == Self.customID ? customEndpoint : localModels.first { $0.id == chosenModelID }
    }

    var noModelFound: Bool { !scanning && localModels.isEmpty && customEndpoint == nil }

    func lookAgain() {
        Task {
            await scanLocalModels()
            if noModelFound { voice.append(.modeNoModel, screen: Step.mode.rawValue) }
        }
    }

    func localSetupChanged(ready: Bool, failed: Bool) {
        guard current == .board, mode == .local else { return }
        if failed {
            voice.append(.boardDownloadFailed, screen: Step.board.rawValue)
        } else if ready {
            voice.append(.boardReady, screen: Step.board.rawValue)
        }
    }

    private func scanLocalModels() async {
        scanning = true
        localModels = await LocalModelProbe.scan()
        scanning = false
        if chosenModelID != Self.customID, chosenModel == nil { chosenModelID = nil }
        Trace.line("onboarding local setup: \(localModels.count) local models found")
    }

    private func keepSavedEndpoint() {
        let settings = AppSettings.current
        let base = settings.authoringEndpointBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = settings.authoringModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty, !model.isEmpty, customEndpoint == nil else { return }
        customEndpoint = LocalModel(runtime: .llama, name: model, baseURL: base)
    }

    func choose(_ model: LocalModel) {
        chosenModelID = model.id
        useChosenModel()
    }

    func chooseCustomEndpoint() {
        chosenModelID = Self.customID
        useChosenModel()
    }

    func testAndUseEndpoint() {
        testingEndpoint = true
        endpointResult = nil
        endpointError = nil
        let url = endpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = endpointModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = endpointKey
        Task {
            let result = await LocalThinking.test(baseURL: url, model: model, key: key)
            testingEndpoint = false
            endpointResult = result
            voice.append(result.passed ? .modeEndpointOK : .modeEndpointFailed, screen: Step.mode.rawValue)
            guard result.passed else { return }
            customEndpoint = LocalModel(runtime: .llama, name: model, baseURL: url)
            customEndpointKey = key
            endpointKey = ""
            chooseCustomEndpoint()
        }
    }

    /// Runs again when onboarding ends, since going back to Mode re-applies the preset.
    private func useChosenModel() {
        guard let chosenModel else { return }
        do {
            try LocalThinking.use(baseURL: chosenModel.baseURL, model: chosenModel.name,
                                  key: chosenModelID == Self.customID ? customEndpointKey : "")
            endpointError = nil
        } catch {
            endpointError = error.localizedDescription
            Trace.line("onboarding local setup: could not save \(chosenModel.name): \(error.localizedDescription)")
        }
    }

    var thinkingSummary: String {
        if mode == .fast { return "Bicycle Cloud" }
        if scanning { return "Looking for local models…" }
        return chosenModel?.name ?? "Not chosen yet"
    }

    // MARK: - First board

    var boardName = ""
    var folder = ""

    let sessions = FirstBoardSessions()
    var chosenSession: RecentAgentSession?
    var tourSelected = true
    private(set) var openingBoard = false

    var recentSessions: [RecentAgentSession]? { sessions.shown }

    func showSessions(of harness: HarnessID?) {
        sessions.filter = harness
        if let chosenSession, !(recentSessions ?? []).contains(chosenSession) {
            self.chosenSession = nil
            folder = ""
        }
    }

    private func loadRecentSessions() async {
        await sessions.load(harnesses: Set(installedAgents.map(\.id)))
        if let chosenSession, !(recentSessions ?? []).contains(chosenSession) { self.chosenSession = nil }
    }

    private(set) var boardFolderError: String?

    func boardFolder() throws -> String {
        guard folder.isEmpty else { return folder }
        let url = SupportDirectories.defaultWorkspaceDirectory
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    var listeningSummary: String {
        mode == .fast ? "Bicycle Cloud" : chosenListening.map { Self.listeningName($0) + " on this Mac" } ?? ""
    }

    var voiceSummary: String {
        mode == .fast ? "Bicycle Cloud" : chosenVoice.map { Self.voiceName($0) + " on this Mac" } ?? ""
    }

    var boardAgent: OnboardingAgent? {
        let signed = signedInAgents
        return signed.first { $0.id == AppSettings.baseHarness } ?? signed.first
    }

    private func openBoard() {
        if let session = chosenSession {
            openingBoard = true
            Task {
                setBoardAgent()
                await app.createBoard(resuming: session, source: "onboarding")
                openingBoard = false
                finishOnboarding()
            }
            return
        }
        let cwd: String
        do {
            cwd = try boardFolder()
            boardFolderError = nil
        } catch {
            boardFolderError = "Could not make Bicycle's workspace: \(error.localizedDescription) "
                + "Try again, or choose a folder."
            return
        }
        let typed = boardName.trimmingCharacters(in: .whitespaces)
        let folderName = (folder as NSString).lastPathComponent
        let name = typed.isEmpty ? (folderName.isEmpty ? "Board" : folderName) : typed
        setBoardAgent()
        let board = Board.headless(name: name, cwd: cwd, agent: AppSettings.baseHarness)
        app.createBoard(name: board.name, cwd: board.cwd, target: board.target, source: "onboarding")
        finishOnboarding()
    }

    private func setBoardAgent() {
        if let signedIn = boardAgent, signedIn.id != AppSettings.baseHarness {
            AppSettings.setBaseHarness(signedIn.id)
        }
    }

    private func finishOnboarding() {
        if mode == .local { useChosenModel() }
        AppSettings.markOnboardingComplete()
        ProductAnalytics.shared.onboardingCompleted(agentsSignedIn: signedInAgents.map(\.id.rawValue))
        Task { await app.voice.reloadSelectedModel() }
        app.reloadVoiceTuning()
        onFinish()
    }

    func takeTour() {
        if let signedIn = boardAgent, signedIn.id != AppSettings.baseHarness {
            AppSettings.setBaseHarness(signedIn.id)
        }
        let agents = installedAgents.map {
            GuideTour.Agent(id: $0.id, name: $0.name, signedIn: auth[$0.id] == .signedIn)
        }
        if mode == .local { useChosenModel() }
        guard app.guideTourV2.start(agents: agents) else {
            boardFolderError = "Could not make Bicycle's workspace for the tour. Try again, or choose a folder."
            return
        }
        AppSettings.markOnboardingComplete()
        ProductAnalytics.shared.onboardingCompleted(agentsSignedIn: signedInAgents.map(\.id.rawValue))
        Task { await app.voice.reloadSelectedModel() }
        app.reloadVoiceTuning()
        onFinish()
    }

    static func tilde(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    func start() {
        arrive(current)
    }
}
