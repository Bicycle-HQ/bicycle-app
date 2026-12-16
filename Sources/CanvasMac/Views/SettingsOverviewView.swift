import Base
import Runtime
import Stage
import Work
import SwiftUI

/// The preset itself is not stored: it is inferred from the settings, so any change reads Custom.
struct OverviewSettingsView: View {
    let manager: SpeechModelManager
    let onTTSVoiceChanged: () -> Void

    @Environment(SettingsRouter.self) private var router
    @Environment(\.colorScheme) private var scheme
    @State private var snapshot = AppSettings.snapshot
    @State private var telemetryEnabled = AppSettings.telemetryEnabled
    @State private var traceTextEnabled = AppSettings.traceTextEnabled

    private var preset: SettingsPreset { SettingsPreset.matching(snapshot) }
    /// Shown as selected while its move waits for sign-in.
    @State private var pendingPreset: SettingsPreset?

    private var shownPreset: SettingsPreset {
        guard let pendingPreset,
              !BicycleAccount.shared.pendingParts.isDisjoint(with: BicycleMove.parts(of: pendingPreset))
        else { return preset }
        return pendingPreset
    }
    private var gaps: OwnEndpointGaps { OwnEndpointGaps(snapshot) }

    var body: some View {
        SettingsPageScroll(page: .overview) {
            SettingsSection(title: "Presets", bare: true) {
                HStack(alignment: .top, spacing: Space.lg) {
                    ForEach(SettingsPreset.choosable, id: \.self) { choice in
                        PresetCard(preset: choice, selected: shownPreset == choice) {
                            let move = BicycleMove.preset(choice, over: AppSettings.snapshot)
                            let needed = choice != .private
                            // Any pick, Private included, replaces a preset waiting for sign-in.
                            pendingPreset = needed && !BicycleAccount.shared.isSignedIn ? choice : nil
                            BicycleAccount.shared.requireSignIn(move, when: needed) {
                                pendingPreset = nil
                                apply(choice)
                            }
                        }
                    }
                }
                BicycleMoveStatus(pendingPreset.map(BicycleMove.parts(of:)) ?? [])
                if preset == .custom {
                    Text("Custom. Your settings match none of the presets. Choosing one "
                         + "changes the settings it lists.")
                        .font(Typography.body)
                        .foregroundStyle(SettingsSky.subtitle(scheme))
                        .shadow(color: SettingsSky.textShadow, radius: 4, y: 1)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !gaps.isEmpty { endpointWarning }
            }
            .id("presets")

            SettingsSection(title: "At a glance", bare: true) {
                VStack(spacing: 0) {
                    glanceRow("Conversation", conversationSummary, page: .conversation)
                    Divider()
                    glanceRow("UI", islandsSummary, page: .islands)
                    Divider()
                    glanceRow("Decides when to send work", decisionsSummary, page: .decisions, anchor: "decisions")
                    Divider()
                    glanceRow("Background agent", agentSummary, page: .agent, anchor: "askEvery")
                    Divider()
                    glanceRow("Knowledge base", memorySummary, page: .memory)
                }
                .settingsGlassCard(radius: 10)
            }

            SettingsSection(title: "Privacy") {
                SettingItem(label: "Performance data", anchor: "telemetry") {
                    Toggle("Share anonymous performance data", isOn: $telemetryEnabled)
                        .onChange(of: telemetryEnabled) { _, on in AppSettings.setTelemetryEnabled(on) }
                    Consequence("Sends timings, errors and what Bicycle decided on each turn. Tied to "
                                + "this Mac's anonymous ID, and to your Bicycle Cloud account when signed in. "
                                + "Off sends nothing at all.")
                }
                SettingItem(label: "Prompts and replies", anchor: "traceText") {
                    Toggle("Share prompts and replies to help fix problems", isOn: $traceTextEnabled)
                        .onChange(of: traceTextEnabled) { _, on in AppSettings.setTraceTextEnabled(on) }
                        .disabled(!telemetryEnabled)
                    Consequence("Adds what you said and what Bicycle answered to that data, so a wrong "
                                + "answer can be traced. Off keeps the words on this Mac.")
                }
            }
        }
        .onAppear { snapshot = AppSettings.snapshot }
    }

    // MARK: - Applying a preset

    /// Same path as onboarding (`SettingsPresetApply`).
    private func apply(_ choice: SettingsPreset) {
        guard let values = choice.values else { return }
        SettingsPresetApply.apply(values, manager: manager, onTTSVoiceChanged: onTTSVoiceChanged)
        snapshot = AppSettings.snapshot
    }

    // MARK: - The endpoint warning

    @ViewBuilder
    private var endpointWarning: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Label("Your own endpoint has no URL yet. Add it on these pages; until then those "
                  + "parts of Bicycle cannot run.", systemImage: "exclamationmark.triangle.fill")
                .font(Typography.body)
                .foregroundStyle(Palette.warning)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Space.md) {
                if gaps.conversation { Button("Conversation") { router.open(.conversation, anchor: "thinking") } }
                if gaps.islands { Button("UI") { router.open(.islands, anchor: "authoringRoute") } }
                if gaps.decisions { Button("Decision making") { router.open(.decisions, anchor: "decisions") } }
            }
            .controlSize(.small)
        }
        .padding(Space.lg)
        .background(Palette.warning.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .settingsGlassCard(radius: 10)
    }

    // MARK: - At a glance

    private func glanceRow(_ title: String, _ value: String, page: SettingsPage, anchor: String? = nil) -> some View {
        Button {
            router.open(page, anchor: anchor)
        } label: {
            HStack(spacing: Space.md) {
                Text(title).font(Typography.body)
                Spacer()
                Text(value)
                    .font(Typography.body)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Image(systemName: "chevron.right")
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.lg)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var conversationSummary: String {
        let settings = AppSettings.current
        let voice: String
        switch settings.ttsEngine {
        case .bicycle:
            voice = BicycleCloudVoice.displayName(for: settings.ttsVoice) ?? "Bicycle Cloud"
        case .pocket, .system:
            voice = settings.ttsEngine.settingsLabel
        }
        return "\(settings.asrModel.settingsLabel) · \(ConversationRoute(snapshot).displayName) · voice \(voice)"
    }

    private var islandsSummary: String {
        let config = AuthoringLLMConfig(rows: snapshot.rows(.authoringLLM))
        return config.authoringEnabled ? "On · \(IslandRoute(snapshot).displayName)" : "Off"
    }

    private var decisionsSummary: String {
        let band: String
        switch UnsureBandChoice(stored: snapshot.rows(.agent)[UnsureBandChoice.storageKey]) {
        case .answer: band = "answers when unsure"
        case .send: band = "sends when unsure"
        }
        return "\(DecisionRoute(snapshot).displayName) · \(band)"
    }

    private var agentSummary: String {
        let agent = AgentConfig(rows: snapshot.rows(.agent))
        let asking = agent.dispatchPolicy.asksBeforeEveryDispatch ? "asks before every dispatch" : "sends right away"
        return "\(AppSettings.baseHarness.displayName) · \(asking)"
    }

    private var memorySummary: String {
        let choice = WorkingMemoryModelChoice(stored: AppConfig(rows: snapshot.rows(.app)).workingMemoryModel)
        return choice == .boardAgent ? "Kept by Claude Opus or GPT-Sol, matching the board" : "Kept by \(choice.label)"
    }
}

private struct PresetCard: View {
    let preset: SettingsPreset
    let selected: Bool
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme

    private var lines: [String] {
        switch preset {
        case .fastest:
            ["Listening and voice on Bicycle Cloud", "Sends work without asking",
             "When unsure, sends an agent", "Bicycle picks agent models"]
        case .balanced:
            ["Listening and voice on Bicycle Cloud", "Sends work without asking",
             "When unsure, asks you first", "Bicycle picks agent models"]
        case .private:
            ["Listening and voice on this Mac", "Conversation, islands and decisions on your own endpoint",
             "Asks before every dispatch", "You pick agent models"]
        case .custom:
            []
        }
    }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: Space.sm) {
                HStack(spacing: 7) {
                    radio
                    Text(preset.displayName).font(Typography.title)
                }
                ForEach(lines, id: \.self) { line in
                    Text(line)
                        .font(Typography.label)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Space.xxl - 2)
            .padding(.vertical, Space.xl)
            .settingsGlassCard(radius: 10, tint: selected ? Glass.bubble(scheme) : nil)
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(SettingsSky.ring, lineWidth: 1.5)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private var radio: some View {
        if selected {
            Circle()
                .fill(SettingsSky.ring)
                .overlay(Circle().fill(.white).frame(width: 5, height: 5))
                .frame(width: 14, height: 14)
        } else {
            Circle()
                .strokeBorder(scheme == .dark ? Color.white.opacity(0.4)
                                              : Color(.sRGB, red: 23 / 255, green: 40 / 255, blue: 80 / 255,
                                                      opacity: 0.35),
                              lineWidth: 1.5)
                .frame(width: 14, height: 14)
        }
    }
}
