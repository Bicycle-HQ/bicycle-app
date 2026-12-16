import Base
import Runtime
import Decide
import SwiftUI

/// The endpoint's key lives in the login Keychain.
struct DecisionsSettingsView: View {
    @State private var decisionRoute: DecisionRoute
    @State private var systemOneEndpoint: String
    @State private var systemOneModel: String
    @State private var systemOneKeyDraft = ""
    @State private var systemOneKeyStored = SystemOneKey(lane: .custom).isStored
    @State private var systemOneKeyError: String?
    @State private var unsureBand: UnsureBandChoice
    @State private var speculativeJev: Bool
    @State private var connectionResult: String?
    @State private var connectionFailed = false
    @State private var testingConnection = false

    init() {
        let systemOne = SystemOneConfiguration.current
        _decisionRoute = State(initialValue: systemOne.provider == .custom ? .ownEndpoint : .bicycleCloud)
        _systemOneEndpoint = State(initialValue: systemOne.customEndpoint)
        _systemOneModel = State(initialValue: systemOne.customModel)
        _unsureBand = State(initialValue: AppSettings.unsureBand)
        _speculativeJev = State(initialValue: AppSettings.speculativeJev)
    }

    var body: some View {
        SettingsPageScroll(page: .decisions) {
            decisionSection
        }
    }

    // MARK: - Decision making

    @ViewBuilder
    private var decisionSection: some View {
        SettingsSection(title: "Decision making",
                        subtitle: "The fast model that decides when a question needs an agent. "
                            + "It never reads a board folder for configuration.") {
            SettingItem(label: "Runs on", anchor: "decisions") {
                let shown = BicycleAccount.shared.pendingParts.contains(.decisions) ? .bicycleCloud : decisionRoute
                HStack(spacing: Space.md) {
                    Picker("Runs on", selection: Binding(get: { shown }, set: { choice in
                        BicycleAccount.shared.requireSignIn(.decisions(from: decisionRoute), when: choice == .bicycleCloud) {
                            decisionRoute = choice
                        }
                    })) {
                        ForEach(DecisionRoute.allCases, id: \.self) { route in
                            Text(route.displayName).tag(route)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 320)
                    BicycleMoveStatus(.decisions)
                }
                .onChange(of: decisionRoute) { _, _ in saveDecisions() }
                Consequence(decisionRoute == .bicycleCloud
                            ? "Bicycle sends every decision to Bicycle Cloud. If it fails, the voice model "
                                + "decides and Bicycle tries Bicycle Cloud again after 30 seconds."
                            : "Bicycle sends every decision to your endpoint. If it fails, the voice model "
                                + "decides and Bicycle tries your endpoint again after 30 seconds. Bicycle on the "
                                + "web decides on Bicycle Cloud, so the same question can be decided differently there.")
                    .onChange(of: decisionRoute) { _, _ in connectionResult = nil }
            }

            if decisionRoute == .ownEndpoint { decisionEndpointFields }

            SettingItem(label: "Connection") {
                Button(testingConnection ? "Testing…" : "Test connection", action: testConnection)
                    .disabled(testingConnection)
                if let connectionResult {
                    Text(connectionResult)
                        .font(Typography.body)
                        .foregroundStyle(connectionFailed ? Palette.danger : Palette.success)
                        .textSelection(.enabled)
                } else {
                    Consequence("Sends one real turn decision and reports the answer time or what went wrong.")
                }
            }

            SettingItem(label: "When Bicycle isn't sure a question needs an agent", anchor: "unsure") {
                Picker("When Bicycle isn't sure a question needs an agent", selection: $unsureBand) {
                    ForEach(UnsureBandChoice.allCases, id: \.self) { choice in
                        Text(choice.displayName).tag(choice)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(maxWidth: 420)
                .onChange(of: unsureBand) { _, _ in
                    try? AppSettings.shared.set(.agent, UnsureBandChoice.storageKey, unsureBand.rawValue)
                }
                Consequence(unsureBandConsequence)
            }

            // On by default.
            SettingItem(label: "Decide while you speak (early board search)", anchor: "speculative") {
                Toggle("Decide while you speak (early board search)", isOn: $speculativeJev)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .onChange(of: speculativeJev) { _, _ in
                        try? AppSettings.shared.set(.agent, SpeculativeTurnRouter.storageKey,
                                                    speculativeJev ? "true" : "false")
                    }
                Consequence(speculativeJev
                            ? "The fast model also decides on your words so far, so Bicycle can start answering "
                                + "the moment you pause, and starts searching this board's documents or memory before "
                                + "you finish when your question needs them. Applies to the next conversation."
                            : "Bicycle decides once you finish speaking, and waits up to a second for that decision.")
            }
        }
    }

    private var unsureBandConsequence: String {
        switch unsureBand {
        case .answer: "Bicycle answers from what it already has. Ask for an agent to send one."
        case .send: "Bicycle sends an agent as if it were sure."
        }
    }

    @ViewBuilder
    private var decisionEndpointFields: some View {
        SettingItem(label: "Endpoint URL") {
            TextField("https://your-endpoint.example/v1/systemone", text: $systemOneEndpoint)
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .onSubmit { saveDecisions() }
                .onChange(of: systemOneEndpoint) { _, _ in saveDecisions() }
            if !systemOneEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let problem = SystemOneRoute.endpointProblem(systemOneEndpoint) {
                Consequence(problem, warns: true)
            } else {
                Consequence("Bicycle posts to this URL exactly as typed. It must speak the System One API, "
                            + "like Ollama's: http://localhost:11434/v1/systemone.")
            }
        }
        SettingItem(label: "Model id") {
            TextField("Whatever your host calls it", text: $systemOneModel)
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .onSubmit { saveDecisions() }
                .onChange(of: systemOneModel) { _, _ in saveDecisions() }
            Consequence("A model trained for System One, such as nimble on Ollama. Chat models can't answer it.")
        }
        SettingItem(label: "API key") {
            HStack(spacing: Space.md) {
                SecureField(systemOneKeyStored ? "Replace the saved key" : "Paste your key",
                            text: $systemOneKeyDraft)
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .onSubmit { saveSystemOneKey() }
                Button("Save", action: saveSystemOneKey)
                    .disabled(systemOneKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if systemOneKeyStored { Button("Clear", action: clearSystemOneKey) }
            }
            if let systemOneKeyError {
                Text(systemOneKeyError)
                    .font(Typography.body)
                    .foregroundStyle(Palette.danger)
            } else {
                Consequence(systemOneKeyStored
                            ? "A key is saved in your login Keychain. Bicycle sends it as a bearer token."
                            : "No key saved. Bicycle sends requests without an Authorization header.")
            }
        }
    }

    // MARK: - Test connection

    private func testConnection() {
        saveDecisions()
        guard let endpoint = SystemOneConfiguration.current.resolvedEndpoint else {
            connectionFailed = true
            connectionResult = decisionRoute == .ownEndpoint
                ? SystemOneRoute.endpointProblem(systemOneEndpoint) ?? "Enter the model id."
                : "Bicycle has no Bicycle Cloud address in this build."
            return
        }
        testingConnection = true
        connectionResult = nil
        Task {
            let outcome = await SystemOneConnectionCheck.run(endpoint: endpoint)
            testingConnection = false
            connectionResult = outcome.message
            if case .failure = outcome { connectionFailed = true } else { connectionFailed = false }
        }
    }

    // MARK: - Saving

    private func saveDecisions() {
        let service = AppSettings.shared
        try? service.set(.agent, DecisionRoute.storageKey, decisionRoute.storedValue)
        try? service.set(.agent, DecisionRoute.endpointKey, systemOneEndpoint)
        try? service.set(.agent, DecisionRoute.modelKey, systemOneModel)
    }

    private func saveSystemOneKey() {
        do {
            try SystemOneKey(lane: .custom).save(systemOneKeyDraft)
            systemOneKeyDraft = ""
            systemOneKeyStored = true
            systemOneKeyError = nil
            connectionResult = nil
        } catch {
            systemOneKeyError = error.localizedDescription
        }
    }

    private func clearSystemOneKey() {
        do {
            try SystemOneKey(lane: .custom).clear()
            systemOneKeyDraft = ""
            systemOneKeyStored = false
            systemOneKeyError = nil
        } catch {
            systemOneKeyError = error.localizedDescription
        }
    }
}
