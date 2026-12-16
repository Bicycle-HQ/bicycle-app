import AppKit
import Base
import Runtime
import Work
import SwiftUI

/// Two routes on purpose (pty `claude setup-token`, or paste a token); both end in the same `CredentialWriter` call.
struct ConnectClaudeView: View {

    /// Nil until Connect is pressed; no pty spawn while drawing the tab.
    @State private var flow: ConnectClaudeModel?
    @State private var storedKind: VoiceCredential.Kind?
    @State private var code = ""
    @State private var pastedToken = ""
    @State private var showManualEntry = false
    @State private var manualProblem: String?
    @State private var replacing = false

    private var credentialFile: URL { VoiceCredential.machineWideFile }

    var body: some View {
        SettingsSection(
            title: "Claude account",
            subtitle: "Bicycle spends this token on its own model calls: the spoken turn when "
                + "the voice agent is on a Claude route, and every explanation card. "
                + "It is stored once on this Mac and shared by every board."
        ) {
            if storedKind != nil, !replacing {
                connectedRow
            } else {
                connectRow
            }

            manualEntry
            footer
        }
        .onAppear { storedKind = VoiceCredential.kindStored(in: credentialFile) }
        // A child left running would hold a `claude` process on an unread pty.
        .onDisappear { flow?.cancel() }
    }

    // MARK: - Already connected

    private var connectedRow: some View {
        HStack(spacing: Space.lg) {
            Label {
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text("Connected — Bicycle can talk and write cards")
                        .font(Typography.title)
                    // Says which kind, never the token.
                    Text(Self.describe(storedKind))
                        .font(Typography.label)
                        .foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Palette.success)
            }
            Spacer()
            Button("Replace…") { replacing = true }
        }
    }

    private static func describe(_ kind: VoiceCredential.Kind?) -> String {
        switch kind {
        case .claudeOAuth:     return "A Claude subscription token, in ~/.canvas-mac/.env"
        case .anthropicAPIKey: return "An Anthropic API key, in ~/.canvas-mac/.env"
        case .openAIAPIKey:    return "An OpenAI API key, in ~/.canvas-mac/.env"
        case .chatGPTSubscription: return "A ChatGPT subscription token"
        case .customAPIKey:    return "A key for your own endpoint, in Settings"
        case .bicycleFastMode:   return "Bicycle Cloud (no local key)"
        case .cursorCLI:       return "The local Cursor CLI (no API key in Bicycle)"
        case nil:              return ""
        }
    }

    // MARK: - Connecting

    @ViewBuilder
    private var connectRow: some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            HStack(spacing: Space.lg) {
                Button("Connect Claude") { startConnecting() }
                    .buttonStyle(.borderedProminent)
                    .disabled(isBusy)
                if isBusy {
                    ProgressView().controlSize(.small)
                    Button("Cancel") { flow?.cancel() }
                }
                if replacing, !isBusy {
                    Button("Keep the current one") { replacing = false }
                }
            }

            if let flow {
                progress(for: flow)
            } else {
                Text("Opens your browser to sign in to Claude, then keeps the token it gives back.")
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private func progress(for flow: ConnectClaudeModel) -> some View {
        VStack(alignment: .leading, spacing: Space.md) {
            if !flow.progressLine.isEmpty {
                Label {
                    Text(flow.progressLine).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    statusIcon(for: flow.state)
                }
                .font(Typography.body)
            }

            // The CLI opens the browser itself; this is a fallback link, never a second automatic open.
            if let url = flow.authorizationURL, !isFinished(flow.state) {
                Button(flow.cliOpenedBrowser ? "Browser didn't open? Open the sign-in page" : "Open the sign-in page") {
                    NSWorkspace.shared.open(url)
                }
                .buttonStyle(.link)
                .font(Typography.label)
            }

            if case .awaitingCode = flow.state {
                HStack(spacing: Space.md) {
                    TextField("Paste the code from your browser", text: $code)
                        .textFieldStyle(.roundedBorder)
                    Button("Continue") { flow.submit(code: code); code = "" }
                        .disabled(code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    @ViewBuilder
    private func statusIcon(for state: ConnectClaudeModel.State) -> some View {
        switch state {
        case .done:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Palette.success)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Palette.warning)
        default:
            Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(.secondary)
        }
    }

    private var isBusy: Bool {
        guard let flow else { return false }
        return !isFinished(flow.state)
    }

    private func isFinished(_ state: ConnectClaudeModel.State) -> Bool {
        switch state {
        case .idle, .done, .failed: return true
        default: return false
        }
    }

    private func startConnecting() {
        manualProblem = nil
        let model = flow ?? makeFlow()
        flow = model
        model.connect()
    }

    /// One `PTYProcess` for the pane's life; `terminate()` lets it launch again.
    private func makeFlow() -> ConnectClaudeModel {
        let terminal = PTYProcess()
        let flow = ConnectClaudeModel(
            credentialFile: credentialFile,
            spawn: { onOutput, onExit in
                guard let binary = PTYProcess.claudeBinary() else {
                    throw PTYProcess.Failure.binaryNotFound(SessionDiscovery.candidateBinaries)
                }
                try terminal.launch(
                    executable: binary,
                    arguments: ["setup-token"],
                    environment: PTYProcess.terminalEnvironment(),
                    onOutput: onOutput,
                    onExit: { code in
                        onExit(code)
                        // Re-read the file: the write in CanvasCore is the fact.
                        refreshStoredKind()
                    }
                )
            },
            sendLine: { terminal.write(line: $0) },
            terminate: { terminal.terminate(); refreshStoredKind() }
        )
        flow.trace = { AppModel.trace("connect — " + $0) }
        return flow
    }

    private func refreshStoredKind() {
        storedKind = VoiceCredential.kindStored(in: credentialFile)
        if storedKind != nil { replacing = false }
    }

    // MARK: - The manual route

    private var manualEntry: some View {
        DisclosureGroup(isExpanded: $showManualEntry) {
            VStack(alignment: .leading, spacing: Space.md) {
                Text("If you already have a token — from another Mac, or from "
                     + "`claude setup-token` in a terminal — paste it here.")
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: Space.md) {
                    // Secure, so it is not legible in a screen recording.
                    SecureField("sk-ant-…", text: $pastedToken)
                        .textFieldStyle(.roundedBorder)
                    Button("Save") { saveManualToken() }
                        .disabled(pastedToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if let manualProblem {
                    Label(manualProblem, systemImage: "exclamationmark.triangle")
                        .font(Typography.label)
                        .foregroundStyle(Palette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, Space.md)
        } label: {
            Text("Paste a token instead").font(Typography.body)
        }
    }

    private func saveManualToken() {
        let model = flow ?? makeFlow()
        flow = model
        model.save(pastedToken: pastedToken)

        if case let .failed(message) = model.state {
            manualProblem = message
            return
        }
        manualProblem = nil
        pastedToken = ""
        refreshStoredKind()
    }

    // MARK: - Where it lands, and where it does not

    /// This token does not sign in coding sessions: `ProcessRunner` never passes it to children; `claude -p` and `codex exec` use their own login.
    private var footer: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            Label(
                """
                The token is written to ~/.canvas-mac/.env, readable only by you. \
                A .env in a board's own folder still wins over it, so a project \
                with its own key keeps using that one.
                """,
                systemImage: "info.circle"
            )
            .font(Typography.label)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            Label(
                """
                It does not sign in the coding sessions. Work you dispatch runs \
                through the claude and codex commands on this Mac, and those use \
                whatever they are already logged into — connecting here changes \
                nothing about them.
                """,
                systemImage: "exclamationmark.circle"
            )
            .font(Typography.label)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}
