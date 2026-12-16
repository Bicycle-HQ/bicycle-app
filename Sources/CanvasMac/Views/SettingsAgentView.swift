import Base
import Runtime
import KnowledgeBase
import Work
import Foundation
import SwiftUI

/// Completion detection lives here under Checks on purpose: with it off, dispatched work ends and never produces a result card.
private struct SpokenName {
    let name: String
    let value: Binding<String>
    let key: String
}

struct BackgroundAgentSettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(SettingsRouter.self) private var router

    @State private var dispatchPolicy: DispatchPolicy
    @State private var baseHarness: Board.Agent
    @State private var boardsToMove: [Board] = []

    @State private var routingMode: BackgroundModelRoutingMode
    @State private var lookupModel: String
    @State private var preferredOpusModel: String
    @State private var preferredSonnetModel: String
    @State private var preferredHaikuModel: String
    @State private var preferredFableModel: String
    @State private var preferredLunaModel: String
    @State private var preferredTerraModel: String
    @State private var preferredSolModel: String
    @State private var preferredAstraModel: String
    @State private var codexLookupModel: String
    @State private var opencodeLookupModel: String
    @State private var piLookupModel: String
    @State private var cursorLookupModel: String
    @State private var lookupEffort: ReasoningEffort
    @State private var codexLookupEffort: ReasoningEffort
    @State private var opencodeLookupEffort: ReasoningEffort
    @State private var piLookupEffort: ReasoningEffort
    @State private var modelLists = HarnessModelLists.shared

    @State private var permissions: BackgroundPermissions

    @State private var explainBeforeMerge: Bool
    @State private var explainBeforeImplement: Bool

    init() {
        let loaded = AppSettings.current
        let snapshot = AppSettings.snapshot
        _dispatchPolicy = State(initialValue: loaded.dispatchPolicy)
        _baseHarness = State(initialValue: AppSettings.baseHarness)
        _routingMode = State(initialValue: loaded.backgroundModelRoutingMode)
        _lookupModel = State(initialValue: loaded.lookupModel)
        _preferredOpusModel = State(initialValue: AppSettings.preferredBackgroundModel(
            for: ModelCatalog.ID.claudeOpus55))
        _preferredSonnetModel = State(initialValue: AppSettings.preferredBackgroundModel(
            for: ModelCatalog.ID.claudeSonnet5))
        _preferredHaikuModel = State(initialValue: AppSettings.preferredBackgroundModel(
            for: ModelCatalog.ID.claudeHaiku45))
        _preferredFableModel = State(initialValue: AppSettings.preferredBackgroundModel(
            for: ModelCatalog.ID.claudeFable51))
        _preferredLunaModel = State(initialValue: AppSettings.preferredBackgroundModel(
            for: ModelCatalog.ID.gpt6Luna))
        _preferredTerraModel = State(initialValue: AppSettings.preferredBackgroundModel(
            for: ModelCatalog.ID.gpt56Terra))
        _preferredSolModel = State(initialValue: AppSettings.preferredBackgroundModel(
            for: ModelCatalog.ID.gpt6Sol))
        _preferredAstraModel = State(initialValue: AppSettings.preferredBackgroundModel(
            for: ModelCatalog.ID.gpt56Astra))
        _codexLookupModel = State(initialValue: loaded.codexLookupModel)
        _opencodeLookupModel = State(initialValue: loaded.opencodeLookupModel)
        _piLookupModel = State(initialValue: loaded.piLookupModel)
        _cursorLookupModel = State(initialValue: loaded.cursorLookupModel)
        _lookupEffort = State(initialValue: loaded.lookupEffort)
        _codexLookupEffort = State(initialValue: loaded.codexLookupEffort)
        _opencodeLookupEffort = State(initialValue: loaded.opencodeLookupEffort)
        _piLookupEffort = State(initialValue: loaded.piLookupEffort)
        _permissions = State(initialValue: BackgroundPermissions(agentRows: snapshot.rows(.agent)))
        _explainBeforeMerge = State(initialValue: loaded.explainBeforeMerge)
        _explainBeforeImplement = State(initialValue: loaded.explainBeforeImplement)
    }

    var body: some View {
        SettingsPageScroll(page: .agent) {
            dispatchSection
            CustomAgentsSection()
            modelSection
            permissionsSection
            connectedAppsSection
            checksSection
        }
        .onAppear {
            model.refreshEventLogSize()
            if let offer = BoardMovePrompt.automaticOffer(manager: model.manager) {
                boardsToMove = offer.boards
            }
        }
        .task {
            // Read once per app session, off the main thread.
            await modelLists.load(.opencode)
            await modelLists.load(.pi)
        }
    }

    // MARK: - Dispatch

    @ViewBuilder
    private var dispatchSection: some View {
        SettingsSection(title: "Dispatch") {
            SettingItem(label: "Ask before every dispatch", anchor: "askEvery") {
                Toggle("Ask before every dispatch", isOn: Binding(
                    get: { dispatchPolicy.asksBeforeEveryDispatch },
                    set: { asks in
                        dispatchPolicy = DispatchPolicy(asksBeforeEveryDispatch: asks)
                        try? AppSettings.shared.set(.agent, "dispatchPolicy", dispatchPolicy.rawValue)
                    }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                Consequence(dispatchPolicy.asksBeforeEveryDispatch
                            ? "Nothing leaves the conversation until you say yes."
                            : "Bicycle sends the brief right away. The agent still asks before steps "
                                + "that need your permission.")
                // The gate is built per conversation; the broker reads this when an agent asks.
                Consequence("Takes effect on your next conversation, and straight away for a question "
                            + "from an agent that is already running.")
            }

            SettingItem(label: "Agent for new boards", anchor: "harness") {
                // Built-ins only: an added agent cannot build a knowledge base.
                Picker("Agent for new boards", selection: $baseHarness) {
                    ForEach(HarnessRegistry.builtIn.ids, id: \.self) { id in
                        Text(id.displayName).tag(id)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(maxWidth: 320)
                .onChange(of: baseHarness) { _, agent in
                    AppSettings.setBaseHarness(agent)
                    boardsToMove = model.manager.boardsNotUsing(agent)
                }
                .boardMoveConfirmation(boards: $boardsToMove, destination: baseHarness,
                                       move: { model.manager.moveBoards(to: baseHarness) },
                                       decline: { AppSettings.setDeclinedBoardMove(baseHarness) })
                Consequence("New boards use this agent for knowledge base creation, and you are asked "
                            + "whether to move existing boards to it. The model and permissions below are "
                            + "the ones this agent uses.")
            }
        }
    }

    // MARK: - Model

    @ViewBuilder
    private var modelSection: some View {
        SettingsSection(title: "Model") {
            SettingItem(label: "Let Bicycle choose the model and effort", anchor: "model") {
                Toggle("Let Bicycle choose the model and effort", isOn: Binding(
                    get: { routingMode == .automatic },
                    set: { automatic in
                        routingMode = automatic ? .automatic : .manual
                        try? AppSettings.shared.set(.agent, "backgroundModelRoutingMode", routingMode.rawValue)
                    }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                Consequence(routingMode == .automatic
                            ? "Bicycle picks per task. Turn this off to choose them yourself."
                            : "Every dispatch uses the model and effort below.")
            }

            if routingMode == .manual {
                SettingItem(label: "\(baseHarness.displayName) model") { modelPicker }
                effortPicker
            }

            if !spokenNames.isEmpty {
                SettingItem(label: "Spoken model names", anchor: "spokenNames") {
                    Grid(alignment: .leading, horizontalSpacing: Space.md, verticalSpacing: Space.sm) {
                        ForEach(spokenNames, id: \.name) { row in
                            GridRow {
                                Text(row.name)
                                    .font(Typography.body)
                                    .gridColumnAlignment(.trailing)
                                TextField("\(row.name) model ID", text: row.value)
                                    .textFieldStyle(.roundedBorder)
                                    .labelsHidden()
                                    .onChange(of: row.value.wrappedValue) { _, value in
                                        try? AppSettings.shared.set(.agent, row.key, value)
                                    }
                            }
                        }
                    }
                    .frame(maxWidth: 420)
                    Consequence("Say a name, like “use Sonnet”, and Bicycle sends the model ID next to it.")
                }
            }
        }
    }

    private var spokenNames: [SpokenName] {
        switch baseHarness {
        case .claude:
            [SpokenName(name: "Opus", value: $preferredOpusModel, key: "preferredClaudeOpusModel"),
             SpokenName(name: "Sonnet", value: $preferredSonnetModel, key: "preferredClaudeSonnetModel"),
             SpokenName(name: "Haiku", value: $preferredHaikuModel, key: "preferredClaudeHaikuModel"),
             SpokenName(name: "Fable", value: $preferredFableModel, key: "preferredClaudeFableModel")]
        case .codex:
            [SpokenName(name: "Luna", value: $preferredLunaModel, key: "preferredCodexLunaModel"),
             SpokenName(name: "Terra", value: $preferredTerraModel, key: "preferredCodexTerraModel"),
             SpokenName(name: "Sol", value: $preferredSolModel, key: "preferredCodexSolModel"),
             SpokenName(name: "Astra", value: $preferredAstraModel, key: "preferredCodexAstraModel")]
        default: []
        }
    }

    @ViewBuilder
    private var modelPicker: some View {
        switch baseHarness {
        case .claude:
            ModelIDPicker(options: ModelCatalog.claudeLookup.filter { RouteLaunchCheck.offers(.claude, model: $0.id) },
                          value: $lookupModel,
                          placeholder: "Model id", onChange: saveModels)
        case .codex:
            ModelIDPicker(options: ModelCatalog.codexLookup.filter { RouteLaunchCheck.offers(.codex, model: $0.id) },
                          value: $codexLookupModel,
                          placeholder: "Model id", onChange: saveModels)
        case .opencode:
            listedModelPicker(.opencode, value: $opencodeLookupModel)
        case .pi:
            listedModelPicker(.pi, value: $piLookupModel)
        case .cursor:
            modelTextField($cursorLookupModel)
            Consequence("Passed to cursor-agent as --model on each dispatch.")
        default:
            Consequence("This agent chooses its own model.")
        }
    }

    @ViewBuilder
    private func listedModelPicker(_ listing: HarnessModelListing, value: Binding<String>) -> some View {
        switch modelLists.outcomes[listing.harness] {
        case let .models(ids):
            ModelIDPicker(
                options: [ModelOption(id: "default", purpose: "the agent's own default")]
                    + ids.map { ModelOption(id: $0, purpose: "") },
                value: value, placeholder: "default or provider/model", onChange: saveModels)
            Consequence("Read from \(listing.commandLine) when this page first opened.")
        case let .unavailable(reason):
            modelTextField(value)
            Consequence(reason)
        case nil:
            modelTextField(value)
            HStack(spacing: Space.sm) {
                ProgressView().controlSize(.small)
                Text("Reading \(listing.displayName) models…")
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func modelTextField(_ value: Binding<String>) -> some View {
        TextField("default or provider/model", text: value)
            .textFieldStyle(.roundedBorder)
            .labelsHidden()
            .onSubmit(saveModels)
            .onChange(of: value.wrappedValue) { _, _ in saveModels() }
    }

    private var chosenModel: String {
        switch baseHarness {
        case .claude: lookupModel
        case .codex: codexLookupModel
        case .opencode: opencodeLookupModel
        case .pi: piLookupModel
        case .cursor: cursorLookupModel
        default: ""
        }
    }

    private var selectedEffort: ReasoningEffort {
        switch baseHarness {
        case .codex: codexLookupEffort
        case .opencode: opencodeLookupEffort
        case .pi: piLookupEffort
        default: lookupEffort
        }
    }

    private var effortBinding: Binding<ReasoningEffort> {
        Binding(get: { selectedEffort }, set: { value in
            switch baseHarness {
            case .codex: codexLookupEffort = value
            case .opencode: opencodeLookupEffort = value
            case .pi: piLookupEffort = value
            default: lookupEffort = value
            }
            saveModels()
        })
    }

    /// A stale stored value is displayed so it can be corrected; the runner clamps at launch.
    private var efforts: [ReasoningEffort] {
        let offered = ReasoningEffort.available(for: baseHarness, model: chosenModel)
        return offered.contains(selectedEffort) ? offered : offered + [selectedEffort]
    }

    private var effortPicker: some View {
        SettingItem(label: baseHarness == .opencode ? "Model variant" : "Effort") {
            Picker("Reasoning effort", selection: effortBinding) {
                ForEach(efforts, id: \.self) { effort in
                    Text(effort.displayName).tag(effort)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(maxWidth: 220)
            Consequence(baseHarness == .opencode
                ? "OpenCode sends this as a model variant. Available variants depend on the provider and model."
                : selectedEffort.consequence)
        }
    }

    // MARK: - Permissions

    @ViewBuilder
    private var permissionsSection: some View {
        SettingsSection(title: "Permissions") {
            SettingItem(label: "Without asking, the agent may", anchor: "permissions") {
                Picker("Without asking, the agent may", selection: $permissions.level) {
                    ForEach(PermissionLevel.allCases, id: \.self) { level in
                        Text(level.displayName).tag(level)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(maxWidth: 420)
                .onChange(of: permissions) { _, _ in savePermissions() }
                Consequence(permissions.level.consequence, warns: permissions.level == .anything)
            }

            switch baseHarness {
            case .claude:
                SettingsAdvanced(anchor: "permissions.advanced") {
                    SettingItem(label: "Claude permission mode") {
                        Picker("Claude permission mode", selection: claudeOverride) {
                            Text("Use the level above").tag(BackgroundPermissions.useLevel)
                            Divider()
                            ForEach(BackgroundPermissionMode.allCases, id: \.self) { mode in
                                Text(mode.displayName).tag(mode.rawValue)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 280)
                        Consequence(permissions.claudeMode.consequence)
                    }
                }
            case .codex:
                SettingsAdvanced(anchor: "permissions.advanced") {
                    SettingItem(label: "Codex sandbox") {
                        Picker("Codex sandbox", selection: codexOverride) {
                            Text("Use the level above").tag(BackgroundPermissions.useLevel)
                            Divider()
                            ForEach(CodexSandboxMode.allCases, id: \.self) { mode in
                                Text(mode.displayName).tag(mode.rawValue)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 280)
                        Consequence(permissions.codexSandbox.consequence)
                    }
                }
            case .cursor:
                SettingsAdvanced(anchor: "permissions.advanced") {
                    SettingItem(label: "Cursor run permissions") {
                        Picker("Cursor run permissions", selection: codexOverride) {
                            Text("Use the level above").tag(BackgroundPermissions.useLevel)
                            Divider()
                            ForEach(CodexSandboxMode.allCases, id: \.self) { mode in
                                Text(mode.displayName).tag(mode.rawValue)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 280)
                        Consequence(cursorSandboxConsequence(permissions.codexSandbox))
                    }
                }
            default:
                Consequence("The level applies to Claude and Codex. \(baseHarness.displayName) "
                            + "uses its own permission settings.")
            }
        }
    }

    private var claudeOverride: Binding<String> {
        Binding(
            get: { permissions.claudeOverride?.rawValue ?? BackgroundPermissions.useLevel },
            set: { permissions.claudeOverride = BackgroundPermissionMode(rawValue: $0) }
        )
    }

    private var codexOverride: Binding<String> {
        Binding(
            get: { permissions.codexOverride?.rawValue ?? BackgroundPermissions.useLevel },
            set: { permissions.codexOverride = CodexSandboxMode(rawValue: $0) }
        )
    }

    // MARK: - Connected apps

    @ViewBuilder
    private var connectedAppsSection: some View {
        SettingsSection(title: "Connected apps",
                        subtitle: "The MCP servers each agent loads, which are the outside apps "
                            + "it can reach.") {
            HStack(spacing: Space.sm) {
                Consequence("Every agent's servers and tools are on their own page.")
                Spacer()
                Button("Open Connected apps") { router.open(.connectedApps) }
                    .controlSize(.small)
            }
        }
        .id("connectedApps")
    }

    // MARK: - Checks

    @ViewBuilder
    private var checksSection: some View {
        SettingsSection(title: "Checks") {
            VStack(alignment: .leading, spacing: Space.xs) {
                Toggle("Before merging, ask me what the change does", isOn: $explainBeforeMerge)
                    .onChange(of: explainBeforeMerge) { _, _ in
                        try? AppSettings.shared.set(.app, "explainBeforeMerge", explainBeforeMerge)
                    }
                Consequence("Off means a merge you have confirmed goes without being explained.")
            }
            .id("checks")

            VStack(alignment: .leading, spacing: Space.xs) {
                Toggle("Before implementing a plan, ask me a couple of questions about it",
                       isOn: $explainBeforeImplement)
                    .onChange(of: explainBeforeImplement) { _, _ in
                        try? AppSettings.shared.set(.app, "explainBeforeImplement", explainBeforeImplement)
                    }
                Consequence("Off means work you have already planned out loud is sent without any questions.")
            }

            completionDetection
                .id("completion")
        }
    }

    @ViewBuilder
    private var completionDetection: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            if case let .settingsUnreadable(detail) = model.hookStatus {
                Label("Could not read ~/.claude/settings.json: \(detail)",
                      systemImage: "exclamationmark.triangle")
                    .font(Typography.body)
                    .foregroundStyle(Palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                HStack(spacing: Space.lg) {
                    Toggle(isOn: Binding(
                        get: { model.completionDetectionEnabled },
                        set: { model.setCompletionDetection($0) }
                    )) {
                        Text("Detect when sessions finish")
                    }
                    if model.completionDetectionEnabled {
                        Text(logSizeLabel)
                            .font(Typography.label)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        Button("Reveal") { model.revealSupportDirectory() }
                            .controlSize(.small)
                        Button("Clear") { model.clearEventLog() }
                            .controlSize(.small)
                            .disabled(model.eventLogBytes == 0)
                    }
                    Spacer()
                }

                if !model.completionDetectionEnabled {
                    Consequence("Off means work you dispatch still runs, and no result card ever "
                                + "arrives for it. Nothing else tells you why.", warns: true)
                    Button("Set up manually instead…") { model.prepareManualInstall() }
                        .controlSize(.small)
                        .help("Bicycle writes only its own hook script; you edit settings.json yourself")
                }

                Consequence(StopHookInstaller.detectionExplanation(enabled: model.completionDetectionEnabled))

                if let message = model.hookMessage {
                    Text(message)
                        .font(Typography.label)
                        .foregroundStyle(model.completionDetectionEnabled
                                         ? AnyShapeStyle(Palette.success)
                                         : AnyShapeStyle(.secondary))
                }
            }
        }
    }

    private var logSizeLabel: String {
        let bytes = model.eventLogBytes
        if bytes == 0 { return "no events" }
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) + " captured"
    }

    // MARK: - Saving

    private func saveModels() {
        let service = AppSettings.shared
        try? service.set(.agent, "lookupModel", lookupModel)
        try? service.set(.agent, "codexLookupModel", codexLookupModel)
        try? service.set(.agent, "opencodeLookupModel", opencodeLookupModel)
        try? service.set(.agent, "piLookupModel", piLookupModel)
        try? service.set(.agent, "cursorLookupModel", cursorLookupModel)
        try? service.set(.agent, "lookupEffort", lookupEffort.rawValue)
        try? service.set(.agent, "codexLookupEffort", codexLookupEffort.rawValue)
        try? service.set(.agent, "opencodeLookupEffort", opencodeLookupEffort.rawValue)
        try? service.set(.agent, "piLookupEffort", piLookupEffort.rawValue)
    }

    private func savePermissions() {
        for (key, value) in permissions.agentRows { try? AppSettings.shared.set(.agent, key, value) }
    }

    private func cursorSandboxConsequence(_ mode: CodexSandboxMode) -> String {
        switch mode {
        case .inherit:
            return "Your own Cursor CLI config decides what the run may touch."
        case .readOnly:
            return "Bicycle does not pass --force; the agent should not auto-approve shell writes."
        case .workspaceWrite, .dangerFullAccess:
            return "Bicycle passes --force so tool calls can run without interactive approval."
        }
    }
}

@MainActor
@Observable
final class HarnessModelLists {
    static let shared = HarnessModelLists()

    private(set) var outcomes: [HarnessID: HarnessModelListing.Outcome] = [:]
    @ObservationIgnored private var loading: Set<HarnessID> = []

    private nonisolated static let timeout: TimeInterval = 15

    func load(_ listing: HarnessModelListing) async {
        guard outcomes[listing.harness] == nil, !loading.contains(listing.harness) else { return }
        loading.insert(listing.harness)
        defer { loading.remove(listing.harness) }
        let path = HarnessRegistry.current.adapter(for: listing.harness)?.executablePath()
        let run = await Self.runOffMain(executable: path, arguments: listing.arguments, timeout: Self.timeout)
        let outcome = listing.interpret(run)
        outcomes[listing.harness] = outcome
        AppModel.trace("settings: \(listing.commandLine) → " + {
            switch outcome {
            case let .models(ids): "\(ids.count) models"
            case let .unavailable(reason): reason
            }
        }())
    }

    /// On a dispatch queue, so a slow CLI (`claude mcp list` takes ~26 s) does not hold a cooperative-pool thread.
    nonisolated static func runOffMain(executable: String?, arguments: [String], timeout: TimeInterval,
                                       currentDirectory: String? = nil) async -> HarnessModelListing.Run {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: run(executable: executable, arguments: arguments,
                                                   timeout: timeout, currentDirectory: currentDirectory))
            }
        }
    }

    /// The CLIs may be scripts found on PATH, and a Dock-launched app has almost none.
    nonisolated static func environment(for executable: String) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        let directory = (executable as NSString).deletingLastPathComponent
        environment["PATH"] = ([directory, LoginShellPath.pathValue, environment["PATH"] ?? ""])
            .filter { !$0.isEmpty }.joined(separator: ":")
        environment["NO_COLOR"] = "1"
        return environment
    }

    /// Blocking.
    nonisolated static func run(executable: String?, arguments: [String], timeout: TimeInterval,
                                currentDirectory: String? = nil) -> HarnessModelListing.Run {
        guard let executable else { return .notInstalled }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let currentDirectory {
            process.currentDirectoryURL = URL(fileURLWithPath: currentDirectory, isDirectory: true)
        }
        process.environment = environment(for: executable)
        SpawnLog.note(label: "harness-cli-run", binary: executable, args: arguments,
                      directory: currentDirectory)
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            return .notInstalled
        }
        // On the ledger, so the privacy-prompt watcher can name this CLI.
        let childPID = process.processIdentifier
        ChildProcessLedger.record(pid: childPID, leadsGroup: false, label: "agent-cli")
        defer { ChildProcessLedger.remove(pid: childPID) }
        // Read while it runs, so a long list cannot fill the pipe and stall it.
        let reader = DispatchQueue.global(qos: .utility)
        let collected = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var data = Data()
        reader.async {
            data = output.fileHandleForReading.readDataToEndOfFile()
            collected.signal()
        }
        guard finished.wait(timeout: .now() + timeout) == .success else {
            process.terminate()
            return .timedOut
        }
        _ = collected.wait(timeout: .now() + 2)
        return .exited(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
    }
}

/// One automatic ask per launch; the picker's own change still asks after this has run.
@MainActor
enum BoardMovePrompt {
    private static var offeredAutomatically = false

    static func automaticOffer(manager: SessionManager) -> (agent: Board.Agent, boards: [Board])? {
        if offeredAutomatically { return nil }
        let agent = AppSettings.baseHarness
        let boards = manager.boardsToOfferMoving(to: agent, declined: AppSettings.declinedBoardMove)
        guard !boards.isEmpty else { return nil }
        offeredAutomatically = true
        return (agent, boards)
    }
}

extension View {
    /// `decline` also runs for a dismiss (Esc).
    func boardMoveConfirmation(boards: Binding<[Board]>, destination: Board.Agent,
                               move: @escaping () -> Void, decline: @escaping () -> Void) -> some View {
        modifier(BoardMoveConfirmationModifier(boards: boards, destination: destination,
                                               move: move, decline: decline))
    }
}

private struct BoardMoveConfirmationModifier: ViewModifier {
    @Binding var boards: [Board]
    let destination: Board.Agent
    let move: () -> Void
    let decline: () -> Void
    /// A class: `@State` would not publish between a button action and the binding's setter.
    @State private var choice = Choice()

    private final class Choice {
        var settled = false
    }

    /// A sheet, not a confirmationDialog: with 82 boards the dialog's buttons fell off the screen.
    func body(content: Content) -> some View {
        content.sheet(isPresented: Binding(
            get: { !boards.isEmpty },
            set: { presented in
                if !presented { finish(moved: false) }
            }
        )) {
            BoardMoveSheet(boards: boards, destination: destination,
                           move: { finish(moved: true) },
                           keep: { finish(moved: false) })
        }
        .onChange(of: boards.count) { _, count in
            if count > 0 { choice.settled = false }
        }
    }

    private func finish(moved: Bool) {
        guard !choice.settled else { return }
        choice.settled = true
        if moved { move() } else { decline() }
        boards = []
    }

    static func agentName(_ board: Board) -> String {
        if case let .headless(agent, _) = board.target { agent.displayName } else { "" }
    }
}

private struct BoardMoveSheet: View {
    let boards: [Board]
    let destination: Board.Agent
    let move: () -> Void
    let keep: () -> Void
    @State private var showBoards = false

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            VStack(alignment: .leading, spacing: Space.xs) {
                Text("Use \(destination.displayName) for your existing boards?")
                    .font(Typography.title)
                Text(subtitle)
                    .font(Typography.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: Space.xs) {
                ForEach(summary, id: \.agent) { row in
                    Text("\(row.agent) — \(row.count) \(row.count == 1 ? "board" : "boards")")
                        .font(Typography.body)
                }
            }

            DisclosureGroup("Show boards", isExpanded: $showBoards) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Space.sm) {
                        ForEach(sortedBoards) { board in
                            HStack(spacing: Space.md) {
                                Text(board.name)
                                    .font(Typography.body)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                let folder = Self.folderName(board)
                                if !folder.isEmpty {
                                    Text(folder)
                                        .font(Typography.label)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer(minLength: Space.md)
                                Text(BoardMoveConfirmationModifier.agentName(board))
                                    .font(Typography.label)
                                    .foregroundStyle(.secondary)
                                    .layoutPriority(1)
                            }
                        }
                    }
                    .padding(.vertical, Space.xs)
                    .padding(.trailing, Space.md)
                }
                .frame(height: min(220, CGFloat(boards.count) * 24 + Space.md))
            }
            .font(Typography.body)

            HStack(spacing: Space.md) {
                Spacer()
                Button("Keep current agents", action: keep)
                    .keyboardShortcut(.cancelAction)
                Button("Move all to \(destination.displayName)", action: move)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(Space.xxxl)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var subtitle: String {
        let count = boards.count
        let noun = count == 1 ? "board is" : "boards are"
        return "New boards use \(destination.displayName) from now on. "
            + "\(count) \(noun) set to another agent."
    }

    private var summary: [(agent: String, count: Int)] {
        Dictionary(grouping: boards, by: BoardMoveConfirmationModifier.agentName)
            .map { (agent: $0.key, count: $0.value.count) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.agent < $1.agent }
    }

    private var sortedBoards: [Board] {
        boards.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func folderName(_ board: Board) -> String {
        URL(fileURLWithPath: board.cwd).lastPathComponent
    }
}
