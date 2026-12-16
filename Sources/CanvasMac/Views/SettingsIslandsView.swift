import AppKit
import Base
import Runtime
import Stage
import Compose
import SwiftUI

/// `IslandRoute` maps the route picker to its three stored keys.
struct IslandsSettingsView: View {
    @State private var authoringEnabled: Bool
    @State private var authoringRoute: AuthoringRoute
    @State private var authoringModel: String
    @State private var authoringEndpointBaseURL: String
    @State private var authoringEndpointEffort: EndpointReasoningEffort
    @State private var authoringSpeed: SpeedMode
    @State private var authoringUsesBicycleDefault: Bool
    /// Cleared the moment it reaches the Keychain.
    @State private var endpointKeyDraft = ""
    @State private var endpointKeyStored = EndpointKey(lane: .authoring).isStored
    @State private var endpointKeyError: String?
    @State private var chatGPTConnected: Bool?
    @State private var authRevision = 0
    @State private var fastModeProbe = FastModeProbe()

    // Not in the settings schema; `AppModel` migrates it at launch.
    @AppStorage(CodeOpenTarget.storageKey) private var codeOpenTarget = CodeOpenTarget.px0
    @AppStorage(DiagramComparisonLayout.storageKey) private var comparisonLayout = DiagramComparisonLayout.split
    /// The turn router reads this per turn.
    @State private var browsesWebByVoice = AppSettings.browsesWebByVoice

    init() {
        let loaded = AppSettings.current
        _authoringEnabled = State(initialValue: loaded.authoringEnabled)
        _authoringRoute = State(initialValue: loaded.authoringRoute)
        _authoringModel = State(initialValue: loaded.authoringModel)
        _authoringEndpointBaseURL = State(initialValue: loaded.authoringEndpointBaseURL)
        _authoringEndpointEffort = State(initialValue: loaded.authoringEndpointEffort)
        _authoringSpeed = State(initialValue: loaded.authoringSpeed)
        _authoringUsesBicycleDefault = State(initialValue: loaded.authoringUsesBicycleDefault)
    }

    var body: some View {
        SettingsPageScroll(page: .islands) {
            SettingsSection(title: "Author") {
                SettingItem(label: "Write explanations onto the board", anchor: "authoring") {
                    Toggle("Write explanations onto the board", isOn: $authoringEnabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .onChange(of: authoringEnabled) { _, _ in
                            try? AppSettings.shared.set(.authoringLLM, "authoringEnabled", authoringEnabled)
                        }
                    Consequence(authoringEnabled
                                ? "Background results are written onto the board as islands."
                                : "Background results are only spoken.")
                }
                if authoringEnabled {
                    routeControls
                    IslandRepairControls()
                }
            }

            SettingsSection(title: "Board") {
                SettingItem(label: "Open code in", anchor: "citations") {
                    Picker("Open code in", selection: $codeOpenTarget) {
                        ForEach(CodeOpenTarget.allCases, id: \.self) { target in
                            Text(Self.title(target)).tag(target)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: 280)
                    if let consequence = Self.consequence(codeOpenTarget) { Consequence(consequence) }
                }
                SettingItem(label: "Before and after diagrams", anchor: "diagramComparison") {
                    Picker("Before and after diagrams", selection: $comparisonLayout) {
                        Text("Split").tag(DiagramComparisonLayout.split)
                        Text("Unified").tag(DiagramComparisonLayout.unified)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 200)
                    Consequence(comparisonLayout == .unified
                                ? "Before and after show side by side in one view."
                                : "Before and after show as tabs.")
                }
            }

            SettingsSection(title: "Slides") {
                SlidesStorageControls()
            }

            SettingsSection(title: "Browser tabs") {
                SettingItem(label: "Browse websites by voice (experimental)", anchor: "browseWebByVoice") {
                    Toggle("Browse websites by voice (experimental)", isOn: $browsesWebByVoice)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .onChange(of: browsesWebByVoice) { _, on in
                            try? AppSettings.shared.set(.agent, AppSettings.browsesWebByVoiceKey,
                                                        on ? "true" : "false")
                        }
                    Consequence("Bicycle can open web pages and send an agent to act on a website when you "
                                + "ask by voice.")
                }
                BrowserCookieControls()
            }
        }
        .task { chatGPTConnected = await ChatGPTVoiceAccount.shared.isConnected() }
        .task { await fastModeProbe.probeIfNeeded() }
    }

    // MARK: - Open code in

    private static func title(_ target: CodeOpenTarget) -> String {
        switch target {
        case .sidePanel: "Side panel"
        case .px0: "px0 on the board"
        case .macApp: "Mac's default app"
        }
    }

    /// px0 ships inside the app, so its choice needs no caption.
    private static func consequence(_ target: CodeOpenTarget) -> String? {
        switch target {
        case .sidePanel:
            "Code opens in the panel on the right of the board. Boards without their own project folder "
                + "open it in px0."
        case .px0:
            nil
        case .macApp:
            "A file opens in whatever owns it on this Mac. A folder's changes have no Mac app, so they open "
                + "in px0 on the board."
        }
    }

    // MARK: - Route

    private var route: IslandRoute {
        _ = authRevision
        return IslandRoute(AppSettings.snapshot.applying([
            SettingsRow(.authoringLLM, "authoringRoute", authoringRoute.rawValue),
            SettingsRow(.authoringLLM, "authoringSpeed", authoringSpeed.rawValue),
            SettingsRow(.authoringLLM, "authoringUsesSaralDefault", authoringUsesBicycleDefault ? "true" : "false"),
        ]))
    }

    @ViewBuilder
    private var routeControls: some View {
        SettingItem(label: "Runs on", anchor: "authoringRoute") {
            let shown = BicycleAccount.shared.pendingParts.contains(.islands) ? .bicycleCloud : route
            HStack(spacing: Space.md) {
                Picker("Runs on", selection: Binding(get: { shown }, set: { choice in
                    BicycleAccount.shared.requireSignIn(.islands(from: route), when: choice == .bicycleCloud) {
                        chooseRoute(choice)
                    }
                })) {
                    ForEach(IslandRoute.allCases, id: \.self) { choice in
                        Text(choice.displayName).tag(choice)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: 280)
                BicycleMoveStatus(.islands)
            }
            Consequence(route.consequence)
            if route != .bicycleCloud {
                RouteAuthStatus(state: RouteAuth.authoring(authoringRoute, chatGPTConnected: chatGPTConnected,
                                                           endpointBaseURL: authoringEndpointBaseURL))
            }
        }

        switch route {
        case .bicycleCloud:
            LaneSpeedControl(
                lane: .card,
                speed: bicycleSpeedBinding,
                resolution: resolution,
                status: fastModeStatus,
                allowance: FastModeAllowance(lane: .card, tokensUsed: 0),
                onChange: {}
            )
        case .claudeAccount, .chatGPTAccount:
            SettingItem(label: "Model") {
                ModelIDPicker(options: ModelCatalog.cardOptions(for: authoringRoute),
                              value: $authoringModel, placeholder: "Model id", onChange: saveFields)
                Consequence(modelHint)
            }
        case .ownEndpoint:
            endpointFields
        }
    }

    private func chooseRoute(_ new: IslandRoute) {
        guard new != route else { return }
        AppSettings.write(new.writes(over: AppSettings.snapshot))
        let loaded = AppSettings.current
        authoringRoute = loaded.authoringRoute
        authoringModel = loaded.authoringModel
        authoringSpeed = loaded.authoringSpeed
        authoringUsesBicycleDefault = loaded.authoringUsesBicycleDefault
        endpointKeyError = nil
        authRevision += 1
    }

    /// Choosing your own subscription leaves Bicycle Cloud for the route underneath.
    private var bicycleSpeedBinding: Binding<SpeedMode> {
        Binding(
            get: { .fast },
            set: { speed in
                guard speed == .ownSubscription else { return }
                switch authoringRoute {
                case .claudeAccount: chooseRoute(.claudeAccount)
                case .chatGPTAccount: chooseRoute(.chatGPTAccount)
                case .customEndpoint: chooseRoute(.ownEndpoint)
                }
            }
        )
    }

    private var fastModeStatus: FastModeStatus {
        FastModeStatus(keySaved: true, hostReachable: fastModeProbe.reachable,
                       remaining: FastModeAllowance(lane: .card, tokensUsed: 0).remaining)
    }

    private var resolution: LaneResolution {
        _ = authRevision
        let hosted: Bool
        if case .satisfied = RouteAuth.authoring(authoringRoute == .customEndpoint ? .claudeAccount : authoringRoute,
                                                 chatGPTConnected: chatGPTConnected) {
            hosted = true
        } else {
            hosted = false
        }
        return LanePrecedence.resolve(LaneInputs(speed: .fast, customEndpointConfigured: false,
                                                 fastMode: fastModeStatus, hostedRouteConfigured: hosted))
    }

    private var modelHint: String {
        let trade = "A bigger model writes a better island and takes longer. "
        guard let fallback = authoringRoute.defaultModel else {
            return trade + "This route has no default: type the model id your endpoint expects."
        }
        return trade + "Leave it empty for \(fallback)."
    }

    // MARK: - Own endpoint

    /// Required: a Keychain secret is invisible, so an empty field and a saved key look identical.
    @ViewBuilder
    private var endpointFields: some View {
        SettingItem(label: "Base URL") {
            TextField("https://your-endpoint.example/v1", text: $authoringEndpointBaseURL)
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .onSubmit { saveFields() }
                .onChange(of: authoringEndpointBaseURL) { _, _ in saveFields() }
            Consequence("https, or http for localhost. Give it with or without the /v1/chat/completions path; "
                        + "Bicycle adds what is missing.")
            Label(AuthoringRoute.toolCallingWarning, systemImage: "exclamationmark.triangle.fill")
                .font(Typography.body)
                .foregroundStyle(Palette.warning)
                .fixedSize(horizontal: false, vertical: true)
        }

        SettingItem(label: "API key") {
            HStack(spacing: Space.md) {
                SecureField(endpointKeyStored ? "Replace the saved key" : "Paste your key",
                            text: $endpointKeyDraft)
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .onSubmit { saveKey() }
                Button("Save", action: saveKey)
                    .disabled(endpointKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if endpointKeyStored { Button("Clear", action: clearKey) }
            }
            if let endpointKeyError {
                Text(endpointKeyError)
                    .font(Typography.body)
                    .foregroundStyle(Palette.danger)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Consequence(endpointKeyStored
                            ? "A key is saved in your login Keychain."
                            : CustomEndpoint.isLocal(base: authoringEndpointBaseURL)
                            ? "Runs on this Mac, so no key is needed."
                            : "No key saved. Islands will not be written until there is one.")
            }
        }

        SettingItem(label: "Model id") {
            TextField("Whatever your host calls it", text: $authoringModel)
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .onSubmit { saveFields() }
                .onChange(of: authoringModel) { _, _ in saveFields() }
            Consequence(modelHint)
        }

        SettingItem(label: "Reasoning") {
            Picker("Reasoning", selection: $authoringEndpointEffort) {
                ForEach(EndpointReasoningEffort.allCases, id: \.self) { effort in
                    Text(effort.displayName).tag(effort)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(maxWidth: 280)
            .onChange(of: authoringEndpointEffort) { _, _ in saveFields() }
            Consequence("An island is read, not heard, so nobody is waiting mid-sentence for it. "
                        + "Medium is the default here where the conversation defaults to low.")
        }
    }

    private func saveKey() {
        do {
            try EndpointKey(lane: .authoring).save(endpointKeyDraft)
            endpointKeyDraft = ""
            endpointKeyStored = true
            endpointKeyError = nil
            authRevision += 1
        } catch {
            endpointKeyError = error.localizedDescription
        }
    }

    private func clearKey() {
        do {
            try EndpointKey(lane: .authoring).clear()
            endpointKeyDraft = ""
            endpointKeyStored = false
            endpointKeyError = nil
            authRevision += 1
        } catch {
            endpointKeyError = error.localizedDescription
        }
    }

    /// The route keys are written by `chooseRoute`.
    private func saveFields() {
        let service = AppSettings.shared
        try? service.set(.authoringLLM, "authoringModel", authoringModel)
        try? service.set(.authoringLLM, "authoringEndpointBaseURL", authoringEndpointBaseURL)
        try? service.set(.authoringLLM, "authoringEndpointEffort", authoringEndpointEffort.rawValue)
    }
}

/// Unshown statements are always fixed in code first.
private struct IslandRepairControls: View {
    @State private var setting = AppSettings.islandRepair

    var body: some View {
        SettingItem(label: "Island repair", anchor: "islandRepair") {
            Picker("Island repair", selection: $setting.mode) {
                ForEach(IslandRepairMode.allCases, id: \.self) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(maxWidth: 360)
            .onChange(of: setting.mode) { _, _ in save() }
            Consequence(consequence)
        }
        switch setting.mode {
        case .claude:
            SettingItem(label: "Repair model") {
                ModelIDPicker(options: ModelCatalog.cardOptions(for: .claudeAccount),
                              value: $setting.claudeModel, placeholder: "Model id", onChange: save)
                Consequence("Runs on your Claude account. Without one, the author's model is used.")
            }
        case .chatGPT:
            SettingItem(label: "Repair model") {
                ModelIDPicker(options: ModelCatalog.cardOptions(for: .chatGPTAccount),
                              value: $setting.chatGPTModel, placeholder: "Model id", onChange: save)
                Consequence("Runs on your ChatGPT account. Without one, the author's model is used.")
            }
        case .off, .boardHarness, .authorModel:
            EmptyView()
        }
    }

    private var consequence: String {
        switch setting.mode {
        case .off:
            return "Blocks the author forgot to place are still placed in code. Islands with other "
                + "errors are not rewritten, and islands get no follow-up questions."
        case .boardHarness:
            return "Blocks the author forgot to place are placed in code. An island with a missing "
                + "block or a broken line is rewritten once, and its follow-up questions are written, "
                + "by the board's harness: Claude Sonnet on a Claude board, GPT-5.6 Terra on a Codex "
                + "board, otherwise whichever account is connected. The fix replaces the island in one "
                + "step when it is ready."
        case .authorModel:
            return "Blocks the author forgot to place are placed in code. The model that wrote the "
                + "island rewrites it once when needed and writes its follow-up questions."
        case .claude, .chatGPT:
            return "Blocks the author forgot to place are placed in code. This model rewrites an island "
                + "once when needed and writes its follow-up questions."
        }
    }

    private func save() { AppSettings.setIslandRepair(setting) }
}

private struct SlidesStorageControls: View {
    @Environment(AppModel.self) private var model
    @State private var bytes: Int64?
    @State private var confirmingRemove = false
    @State private var failure: String?

    var body: some View {
        SettingItem(label: "Slides", anchor: "slides") {
            HStack(spacing: Space.md) {
                Text(summary).font(Typography.body).foregroundStyle(.secondary)
                Spacer()
                if (bytes ?? 0) > 0 {
                    Button("Remove", role: .destructive) { confirmingRemove = true }
                }
            }
            Consequence(failure ?? "Decks you make by voice live in \(model.slidesSetup.workspace.folder.path). "
                        + "Remove deletes them and the installed packages; the next slide request installs again.")
        }
        .task { await measure() }
        .confirmationDialog("Remove slides and every deck in them?", isPresented: $confirmingRemove) {
            Button("Remove", role: .destructive) { remove() }
        }
    }

    private var summary: String {
        guard let bytes else { return "Measuring…" }
        return bytes == 0 ? "Not installed"
            : "Installed · \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) on disk"
    }

    private func measure() async {
        let workspace = model.slidesSetup.workspace
        bytes = await Task.detached(priority: .utility) { workspace.totalBytes() }.value
    }

    private func remove() {
        do {
            try model.slidesSetup.remove()
            failure = nil
        } catch {
            failure = "Couldn't remove the slides folder: \(error.localizedDescription)"
        }
        Task { await measure() }
    }
}

/// Chrome and Safari need a user-exported cookies file: Bicycle never reads their encrypted stores.
private struct BrowserCookieControls: View {
    @AppStorage(BrowserTabPrefs.importsCookiesKey) private var importsCookies = false
    @State private var defaultBrowser = BrowserCookieImport().defaultBrowser()
    @State private var importStatus: String?

    var body: some View {
        SettingItem(label: "Bring in my sign-ins", anchor: "browserCookies") {
            Toggle("Import cookies from my default browser", isOn: $importsCookies)
                .toggleStyle(.switch)
                // Turning it on re-imports every site.
                .onChange(of: importsCookies) { _, on in
                    if on { BrowserTabPrefs.clearImportedHosts() }
                }
            Consequence(consequence)
        }
        if importsCookies, !defaultBrowser.autoReadable {
            SettingItem(label: "Import a cookies file") {
                Text(BrowserCookieImport.exportSteps(for: defaultBrowser))
                    .font(Typography.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: Space.md) {
                    Button("Choose cookies file…", action: importFile)
                    if let importStatus {
                        Text(importStatus).font(Typography.body).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var consequence: String {
        guard importsCookies else {
            return "Off, a browser tab starts signed out. Sign in once inside the tab and it stays."
        }
        switch defaultBrowser {
        case .firefox:
            return "A browser tab brings in your Firefox sign-in for a site the first time it opens it."
        case .needsFileImport(let name):
            return "\(name) keeps its cookies encrypted, so Bicycle can’t read them directly. "
                + "Export a cookies file from \(name) and import it below."
        case .unknown:
            return "Bicycle couldn’t tell which browser is your default. Import a cookies file below."
        }
    }

    private func importFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Choose the cookies file you exported from your browser"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { @MainActor in
            do {
                let count = try await BrowserTabPrefs.importCookies(fromFile: url)
                importStatus = "Imported \(count) cookie\(count == 1 ? "" : "s")."
            } catch {
                importStatus = "Couldn’t read cookies from that file."
            }
        }
    }
}
