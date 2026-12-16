import AppKit
import Base
import Work
import SwiftUI

/// Authentication stays its own page; model pages only show its state.
struct ProvidersSettingsView: View {
    var body: some View {
        SettingsPageScroll(page: .accounts) {
            BicycleAccountSection()
                .id("saralAccount")
            ConnectClaudeView()
                .id("accounts")
            ClaudeCodeSignInSection()
            ChatGPTAccountSection()
            CustomEndpointKeysSection()
        }
    }
}

// MARK: - ChatGPT

/// Subscription (Keychain) and API key (`.env`) are separate credentials; the UI says so.
struct ChatGPTAccountSection: View {
    @State private var deviceCode: String?
    @State private var status = ""
    @State private var openAIKey = ""
    @State private var connected = false
    @State private var connecting = false
    private var reconnect: ChatGPTReconnectNotice { ChatGPTReconnectNotice.shared }

    var body: some View {
        SettingsSection(
            title: "ChatGPT account",
            subtitle: "Connect once to use ChatGPT models for the conversation and islands. "
                + "Bicycle stores the renewable subscription credential in your Keychain."
        ) {
            if connected, reconnect.needed {
                Label("Needs reconnecting", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(Palette.warning)
                Consequence("ChatGPT refused the stored sign-in. Sign in again to keep using ChatGPT models.")
                HStack(spacing: Space.lg) {
                    Button("Reconnect ChatGPT") { connect() }
                        .buttonStyle(.borderedProminent)
                        .disabled(connecting)
                    Spacer()
                    Button("Disconnect") { disconnect() }
                }
                if let deviceCode {
                    Text("Enter this code in the browser: \(deviceCode)")
                        .font(Typography.title)
                    Button("Open ChatGPT approval page") {
                        NSWorkspace.shared.open(URL(string: "https://auth.openai.com/codex/device")!)
                    }
                }
            } else if connected {
                HStack(spacing: Space.lg) {
                    Label("Connected", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(Palette.success)
                    Spacer()
                    Button("Disconnect") { disconnect() }
                }
            } else {
                Button("Connect ChatGPT") { connect() }
                    .buttonStyle(.borderedProminent)
                    .disabled(connecting)
                if let deviceCode {
                    Text("Enter this code in the browser: \(deviceCode)")
                        .font(Typography.title)
                    Button("Open ChatGPT approval page") {
                        NSWorkspace.shared.open(URL(string: "https://auth.openai.com/codex/device")!)
                    }
                }
            }
            if !status.isEmpty { Consequence(status) }

            Text("OpenAI API key").font(Typography.body).foregroundStyle(.secondary)
            Consequence("The GPT-4.1 mini route uses an OpenAI API key. It is a separate "
                        + "credential from the ChatGPT subscription above, and connecting one "
                        + "does not supply the other.")
            HStack(spacing: Space.md) {
                SecureField("OpenAI API key", text: $openAIKey)
                    .textFieldStyle(.roundedBorder)
                Button("Save API key") { saveOpenAIKey() }
                    .disabled(openAIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .task { connected = await ChatGPTVoiceAccount.shared.isConnected() }
    }

    private func connect() {
        connecting = true
        status = "Starting ChatGPT sign-in…"
        Task {
            do {
                try await ChatGPTVoiceAccount.shared.connect { code in
                    await MainActor.run {
                        deviceCode = code
                        status = "Approve the code in your browser."
                    }
                }
                connected = true
                status = "Connected. Choose ChatGPT on the Conversation or UI page."
            } catch {
                status = "ChatGPT sign-in did not complete."
            }
            connecting = false
        }
    }

    private func disconnect() {
        Task {
            try? await ChatGPTVoiceAccount.shared.disconnect()
            connected = false
            deviceCode = nil
            status = "Disconnected."
        }
    }

    private func saveOpenAIKey() {
        do {
            try CredentialWriter.upsert(
                key: "OPENAI_API_KEY", value: openAIKey, into: VoiceCredential.machineWideFile)
            openAIKey = ""
            status = "OpenAI API key saved. GPT-4.1 mini is ready for voice mode."
        } catch {
            status = "The OpenAI API key could not be saved."
        }
    }
}

// MARK: - Custom endpoints

/// Two keys because the voice and card lanes can point at different hosts. An empty voice host uses the card key.
struct CustomEndpointKeysSection: View {
    @State private var cardKeyDraft = ""
    @State private var voiceKeyDraft = ""
    @State private var cardKeyStored = EndpointKey(lane: .authoring).isStored
    @State private var voiceKeyStored = EndpointKey(lane: .voice).isStored
    @State private var problem: String?
    @State private var settings = AppSettings.current

    var body: some View {
        SettingsSection(
            title: "Your own endpoints",
            subtitle: "A key each for the two lanes that can point at a host you supply. "
                + "The host itself is set on the Conversation and UI pages."
        ) {
            keyRow(
                title: "UI",
                host: settings.authoringEndpointBaseURL,
                stored: cardKeyStored,
                draft: $cardKeyDraft,
                save: { save(lane: .authoring) },
                clear: { clear(lane: .authoring) }
            )

            keyRow(
                title: "Conversation",
                host: settings.voiceEndpointBaseURL,
                stored: voiceKeyStored,
                draft: $voiceKeyDraft,
                save: { save(lane: .voice) },
                clear: { clear(lane: .voice) },
                sharesCardKey: settings.voiceSharesAuthoringEndpoint
            )

            if let problem {
                Text(problem)
                    .font(Typography.body)
                    .foregroundStyle(Palette.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear {
            settings = AppSettings.current
            cardKeyStored = EndpointKey(lane: .authoring).isStored
            voiceKeyStored = EndpointKey(lane: .voice).isStored
        }
    }

    @ViewBuilder
    private func keyRow(
        title: String,
        host: String,
        stored: Bool,
        draft: Binding<String>,
        save: @escaping () -> Void,
        clear: @escaping () -> Void,
        sharesCardKey: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text(title).font(Typography.body)

            if sharesCardKey {
                Consequence("No host of its own, so it spends the islands key above.")
            } else {
                HStack(spacing: Space.md) {
                    SecureField(stored ? "Replace the saved key" : "Paste this host's key",
                                text: draft)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(save)
                    Button("Save", action: save)
                        .disabled(draft.wrappedValue
                            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if stored { Button("Clear", action: clear) }
                }

                Consequence(statusLine(stored: stored, host: host))
            }
        }
    }

    private func statusLine(stored: Bool, host: String) -> String {
        let where_ = host.isEmpty ? "No host set yet." : "Host: \(host)."
        return stored
            ? where_ + " A key is saved in your login Keychain."
            : where_ + " No key saved."
    }

    private func save(lane: EndpointKey.Lane) {
        let draft = lane == .authoring ? cardKeyDraft : voiceKeyDraft
        do {
            try EndpointKey(lane: lane).save(draft)
            // Dropped as soon as it is stored.
            if lane == .authoring {
                cardKeyDraft = ""
                cardKeyStored = true
            } else {
                voiceKeyDraft = ""
                voiceKeyStored = true
            }
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }

    private func clear(lane: EndpointKey.Lane) {
        do {
            try EndpointKey(lane: lane).clear()
            if lane == .authoring {
                cardKeyDraft = ""
                cardKeyStored = false
            } else {
                voiceKeyDraft = ""
                voiceKeyStored = false
            }
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }
}
