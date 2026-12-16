import AppKit
import Base
import Runtime
import SwiftUI

/// Each page writes only the keys it owns, one at a time through `SettingsService.set`, so pages sharing a config cannot erase each other's half.
struct SettingsView: View {
    let manager: SpeechModelManager
    /// Applies a new voice immediately; other settings apply on close.
    let onTTSVoiceChanged: () -> Void
    /// Reloaded when the window goes away, so a chosen model takes effect without a relaunch.
    let onClose: () -> Void

    @State private var router = SettingsRouter()

    var body: some View {
        HStack(spacing: 0) {
            SettingsSidebar()
            detail
                // A fresh page each time, so it reads stored settings, including what a preset wrote.
                .id(router.query.isEmpty ? router.page.rawValue : "search")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .top) { SettingsTitlebarFade() }
        }
        .frame(width: 820, height: 640)
        .background { SettingsSkyBackground() }
        // Applied outside the fixed frame; inside it, the band above the title bar stays grey.
        .ignoresSafeArea()
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .background(TransparentTitlebarChrome())
        .preferredColorScheme(SkyClock.shared.colorScheme)
        .environment(router)
        .onChange(of: DevMode.shared.isOn) { _, on in
            if !on, router.page == .devMode { router.open(.developer) }
        }
        .onDisappear(perform: onClose)
    }

    @ViewBuilder
    private var detail: some View {
        if !router.query.isEmpty {
            SettingsSearchResults()
        } else {
            switch router.page {
            case .overview: OverviewSettingsView(manager: manager, onTTSVoiceChanged: onTTSVoiceChanged)
            case .conversation: ConversationSettingsView(manager: manager, onTTSVoiceChanged: onTTSVoiceChanged)
            case .islands: IslandsSettingsView()
            case .notifications: NotificationsSettingsView()
            case .camera: CameraSettingsView()
            case .decisions: DecisionsSettingsView()
            case .agent: BackgroundAgentSettingsView()
            case .connectedApps: ConnectedAppsSettingsView()
            case .remoteAccess: RemoteAccessSettingsView()
            case .memory: MemorySettingsView()
            case .accounts: ProvidersSettingsView()
            case .permissions: PermissionsSettingsView()
            case .developer: DeveloperSettingsView(manager: manager)
            case .devMode: DevModeSettingsView()
            }
        }
    }
}

enum SettingsPage: String, CaseIterable, Hashable, Identifiable {
    case overview
    case conversation
    case islands
    case notifications
    case camera
    case decisions
    case agent
    case connectedApps
    case remoteAccess
    case memory
    case accounts
    case permissions
    case developer
    case devMode

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: "Overview"
        case .conversation: "Conversation"
        case .islands: "UI"
        case .notifications: "Notifications"
        case .camera: "Camera"
        case .decisions: "Decision making"
        case .agent: "Background agent"
        case .connectedApps: "Connected apps"
        case .remoteAccess: "Remote access"
        case .memory: "Knowledge base"
        case .accounts: "Accounts"
        case .permissions: "Permissions"
        case .developer: "Developer"
        case .devMode: "Dev mode settings"
        }
    }

    var summary: String {
        switch self {
        case .overview: "How Bicycle behaves, at a glance."
        case .conversation: "How Bicycle listens, thinks and talks back."
        case .islands: "What Bicycle draws on the board."
        case .notifications: "When Bicycle speaks up, shows a banner, or only adds to the list."
        case .camera: "Eye scrolling: where you look scrolls islands and pans the board."
        case .decisions: "Which model decides when to send work to a background agent."
        case .agent: "Who does the work, and what it may do."
        case .connectedApps: "The MCP servers each agent loads, and the tools each one offers. "
            + "Bicycle checks every agent when this page opens."
        case .remoteAccess: "Control this Mac's boards from the web, over Tailscale."
        case .memory: "What Bicycle keeps between turns and sessions."
        case .accounts: "Sign-ins and keys Bicycle uses for its own model calls."
        case .permissions: "What macOS currently allows Bicycle to do."
        case .developer: "Diagnostics and on-device models."
        case .devMode: "Tuning that applies only while dev mode is on. Turn dev mode off and Bicycle "
            + "uses the shipped values again."
        }
    }

    var systemImage: String {
        switch self {
        case .overview: "circle.grid.2x2"
        case .conversation: "waveform"
        case .islands: "rectangle.on.rectangle"
        case .notifications: "bell"
        case .camera: "eye"
        case .decisions: "arrow.triangle.branch"
        case .agent: "arrow.up.forward.app"
        case .connectedApps: "puzzlepiece.extension"
        case .remoteAccess: "network"
        case .memory: "bookmark"
        case .accounts: "person.crop.circle"
        case .permissions: "checkmark.shield"
        case .developer: "chevron.left.forwardslash.chevron.right"
        case .devMode: "hammer"
        }
    }
}

@MainActor
@Observable
final class SettingsRouter {
    var page: SettingsPage = .overview
    var query = ""
    var anchor: String?

    func open(_ page: SettingsPage, anchor: String? = nil) {
        query = ""
        self.page = page
        self.anchor = anchor
    }

    func openAccounts() { open(.accounts) }
}

// MARK: - The shapes every page is built from

struct SettingsPageScroll<Content: View>: View {
    let page: SettingsPage
    @ViewBuilder let content: () -> Content
    @Environment(SettingsRouter.self) private var router

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: Space.xxl + 2) {
                    SettingsPageHeader(title: page.title, summary: page.summary)
                    content()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 30)
                .padding(.top, SettingsTitlebarFade.pageTop)
                .padding(.bottom, 30)
            }
            .task(id: router.anchor) {
                guard let anchor = router.anchor else { return }
                // One layout pass first, so an Advanced group the anchor opened has its rows.
                try? await Task.sleep(for: .milliseconds(80))
                withAnimation { proxy.scrollTo(anchor, anchor: .top) }
                router.anchor = nil
            }
        }
    }
}

/// `bare` leaves the card off, for a group whose content brings its own cards.
struct SettingsSection<Content: View>: View {
    let title: String
    var subtitle: String?
    var bare = false
    @ViewBuilder let content: () -> Content
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if bare {
            VStack(alignment: .leading, spacing: Space.md) {
                Text(title.uppercased())
                    .font(.system(size: 11, weight: .semibold))
                    .kerning(0.66)
                    .foregroundStyle(SettingsSky.subtitle(scheme))
                    .shadow(color: SettingsSky.textShadow, radius: 4, y: 1)
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: Space.md) {
                Text(title).font(Typography.title)
                if let subtitle {
                    Text(subtitle)
                        .font(Typography.body)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                content()
            }
            .padding(Space.xxl)
            .frame(maxWidth: .infinity, alignment: .leading)
            .settingsGlassCard()
        }
    }
}

/// `anchor` is what search results scroll to.
struct SettingItem<Content: View>: View {
    let label: String
    var anchor: String?
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text(label)
                .font(Typography.body)
                .foregroundStyle(.secondary)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .id(anchor ?? label)
    }
}

struct SettingsAdvanced<Content: View>: View {
    let anchor: String
    @ViewBuilder let content: () -> Content
    @State private var expanded = false
    @Environment(SettingsRouter.self) private var router

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: Space.xxl) {
                content()
            }
            .padding(.top, Space.md)
        } label: {
            Text("Advanced")
                .font(Typography.body)
                .foregroundStyle(.secondary)
        }
        .id(anchor)
        .onAppear { if router.anchor == anchor { expanded = true } }
    }
}

struct Consequence: View {
    let text: String
    var warns = false

    init(_ text: String, warns: Bool = false) {
        self.text = text
        self.warns = warns
    }

    var body: some View {
        Text(text)
            .font(Typography.body)
            .foregroundStyle(warns ? AnyShapeStyle(Palette.warning) : AnyShapeStyle(.secondary))
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct SettingsPageHeader: View {
    let title: String
    let summary: String
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            Text(title)
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(SettingsSky.title(scheme))
            Text(summary)
                .foregroundStyle(SettingsSky.subtitle(scheme))
                .fixedSize(horizontal: false, vertical: true)
        }
        .shadow(color: SettingsSky.textShadow, radius: 4, y: 1)
    }
}

/// Only for numbers measured on this machine (speech recognition); LLM latency depends on host, prompt and network.
struct SpeedBars: View {
    /// Four is fastest.
    let filled: Int
    let figure: String
    let caption: String

    var body: some View {
        HStack(spacing: Space.md) {
            HStack(spacing: Space.xxs) {
                ForEach(0..<4, id: \.self) { index in
                    RoundedRectangle(cornerRadius: 2)
                        .fill(index < filled
                              ? AnyShapeStyle(Color.accentColor)
                              : AnyShapeStyle(.quaternary))
                        .frame(width: 10, height: 4 + CGFloat(index) * 4)
                }
            }
            .frame(height: 16, alignment: .bottom)

            Text(figure)
                .font(Typography.body)
                .monospacedDigit()
            Text(caption)
                .font(Typography.label)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Search

/// A setting inside an Advanced group points at that group, which opens with the page.
struct SettingsSearchEntry: Identifiable {
    let label: String
    let page: SettingsPage
    let anchor: String
    var keywords: [String] = []
    var devModeOnly = false

    var id: String { page.rawValue + "." + label }

    func matches(_ query: String) -> Bool {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return false }
        return ([label] + keywords).contains { $0.lowercased().contains(needle) }
    }

    static let all: [SettingsSearchEntry] = [
        SettingsSearchEntry(label: "Presets", page: .overview, anchor: "presets",
                            keywords: ["fastest", "balanced", "private", "custom"]),
        SettingsSearchEntry(label: "Recognition", page: .conversation, anchor: "recognition",
                            keywords: ["speech", "listening", "transcription"]),
        SettingsSearchEntry(label: "Decide when I've finished speaking", page: .conversation, anchor: "smartTurn",
                            keywords: ["smart turn", "pause"]),
        SettingsSearchEntry(label: "Stop listening after no speech", page: .conversation, anchor: "noSpeech",
                            keywords: ["timeout", "silence"]),
        SettingsSearchEntry(label: "Wait after drawing before replying", page: .conversation, anchor: "drawingWait",
                            keywords: ["whiteboard", "drawing", "edit", "quiet"]),
        SettingsSearchEntry(label: "Microphone processing", page: .conversation, anchor: "microphone",
                            keywords: ["echo", "noise", "other voices", "learn my voice", "voice sample"]),
        SettingsSearchEntry(label: "Save microphone recordings", page: .conversation,
                            anchor: "microphoneRecording", keywords: ["record", "audio", "wav"],
                            devModeOnly: true),
        SettingsSearchEntry(label: "Recognition runs on", page: .conversation, anchor: "listening.advanced",
                            keywords: ["neural engine", "placement"]),
        SettingsSearchEntry(label: "Streaming chunk size", page: .conversation, anchor: "listening.advanced"),
        SettingsSearchEntry(label: "Recognition language", page: .conversation, anchor: "listening.advanced"),
        SettingsSearchEntry(label: "Conversation model", page: .conversation, anchor: "thinking",
                            keywords: ["route", "runs on", "endpoint", "cursor", "cursor-agent"]),
        SettingsSearchEntry(label: "Speed", page: .conversation, anchor: "thinking", keywords: ["fast mode"]),
        SettingsSearchEntry(label: "Teaching depth", page: .conversation, anchor: "teaching-depth",
                            keywords: ["quick", "deep", "theory", "explain"]),
        SettingsSearchEntry(label: "Voice engine", page: .conversation, anchor: "voiceEngine",
                            keywords: ["speaking", "speech"]),
        SettingsSearchEntry(label: "Voice", page: .conversation, anchor: "voice"),
        SettingsSearchEntry(label: "Start speaking after", page: .conversation, anchor: "speaking.advanced"),
        SettingsSearchEntry(label: "Speech chunking", page: .conversation, anchor: "speaking.advanced"),
        SettingsSearchEntry(label: "Speech runs on", page: .conversation, anchor: "speaking.advanced",
                            keywords: ["synthesis", "placement"]),
        SettingsSearchEntry(label: "Keyboard", page: .conversation, anchor: "keyboard",
                            keywords: ["hotkey", "option key", "control key", "shortcut", "call", "turn off", "disable"]),
        SettingsSearchEntry(label: "Call hotkey", page: .conversation, anchor: "hotkeyKey",
                            keywords: ["option", "control", "keyboard", "start", "stop"]),
        SettingsSearchEntry(label: "Write explanations onto the board", page: .islands, anchor: "authoring",
                            keywords: ["islands", "cards"]),
        SettingsSearchEntry(label: "UI model", page: .islands, anchor: "authoringRoute",
                            keywords: ["route", "runs on", "endpoint", "islands"]),
        SettingsSearchEntry(label: "Island repair", page: .islands, anchor: "islandRepair",
                            keywords: ["repair", "fix", "follow-up questions", "rewrite"]),
        SettingsSearchEntry(label: "Open code in", page: .islands, anchor: "citations",
                            keywords: ["islands", "code citations", "px0", "side panel", "editor"]),
        SettingsSearchEntry(label: "Before and after diagrams", page: .islands, anchor: "diagramComparison",
                            keywords: ["split", "unified", "side by side", "before", "after", "architecture"]),
        SettingsSearchEntry(label: "Browse websites by voice (experimental)", page: .islands,
                            anchor: "browseWebByVoice", keywords: ["browser", "web", "website", "tab"]),
        SettingsSearchEntry(label: "Decision making", page: .decisions, anchor: "decisions",
                            keywords: ["decides when to send work"]),
        SettingsSearchEntry(label: "When Bicycle isn't sure a question needs an agent", page: .decisions,
                            anchor: "unsure", keywords: ["unsure"]),
        SettingsSearchEntry(label: "Decide while you speak (early board search)", page: .decisions,
                            anchor: "speculative",
                            keywords: ["speculative", "partial", "trace", "board memory", "search"]),
        SettingsSearchEntry(label: "Ask before every dispatch", page: .agent, anchor: "askEvery",
                            keywords: ["confirm"]),
        SettingsSearchEntry(label: "Agent for new boards", page: .agent, anchor: "harness",
                            keywords: ["harness", "claude", "codex", "cursor", "opencode", "pi"]),
        SettingsSearchEntry(label: "Background model", page: .agent, anchor: "model",
                            keywords: ["automatic", "model selection"]),
        SettingsSearchEntry(label: "Reasoning effort", page: .agent, anchor: "model"),
        SettingsSearchEntry(label: "Without asking, the agent may", page: .agent, anchor: "permissions",
                            keywords: ["permissions", "permission mode", "sandbox"]),
        SettingsSearchEntry(label: "Control this Mac's boards from the web", page: .remoteAccess, anchor: "remoteAccess",
                            keywords: ["remote", "tailscale", "phone", "web"]),
        SettingsSearchEntry(label: "Connected apps", page: .connectedApps, anchor: "connectedApps.claude",
                            keywords: ["mcp", "servers", "connectors", "plugins", "tools"]),
        SettingsSearchEntry(label: "Before merging, ask me what the change does", page: .agent, anchor: "checks",
                            keywords: ["say it back"]),
        SettingsSearchEntry(label: "Before implementing a plan, ask me about it", page: .agent, anchor: "checks"),
        SettingsSearchEntry(label: "Detect when sessions finish", page: .agent, anchor: "completion",
                            keywords: ["stop hook", "result card"]),
        SettingsSearchEntry(label: "Knowledge base model", page: .memory, anchor: "memoryModel",
                            keywords: ["knowledge base"]),
        SettingsSearchEntry(label: "Reasoning effort for building the knowledge base", page: .memory,
                            anchor: "knowledgeBaseEffort", keywords: ["knowledge base", "effort"]),
        SettingsSearchEntry(label: "Reasoning effort for keeping it current", page: .memory,
                            anchor: "workingMemoryEffort", keywords: ["knowledge base", "effort"]),
        SettingsSearchEntry(label: "Rerank board evidence", page: .memory, anchor: "rerank"),
        SettingsSearchEntry(label: "Search project documents", page: .memory, anchor: "documents",
                            keywords: ["knowledge base", "index"]),
        SettingsSearchEntry(label: "Speculative RAG", page: .memory, anchor: "documents"),
        SettingsSearchEntry(label: "Bicycle Cloud account", page: .accounts, anchor: "saralAccount",
                            keywords: ["sign in", "sign out", "google", "email"]),
        SettingsSearchEntry(label: "Claude account", page: .accounts, anchor: "accounts", keywords: ["sign in"]),
        SettingsSearchEntry(label: "ChatGPT account", page: .accounts, anchor: "accounts", keywords: ["sign in"]),
        SettingsSearchEntry(label: "OpenAI API key", page: .accounts, anchor: "accounts"),
        SettingsSearchEntry(label: "Your own endpoint keys", page: .accounts, anchor: "accounts"),
        SettingsSearchEntry(label: "Eye scrolling", page: .camera, anchor: "eyeScrolling",
                            keywords: ["camera", "gaze", "eye tracking"]),
        SettingsSearchEntry(label: "Calibrate eye scrolling", page: .camera, anchor: "eyeScrollingCalibrate",
                            keywords: ["camera", "gaze"]),
        SettingsSearchEntry(label: "Microphone access", page: .permissions, anchor: "permissions"),
        SettingsSearchEntry(label: "Screen Recording", page: .permissions, anchor: "permissions"),
        SettingsSearchEntry(label: "Accessibility", page: .permissions, anchor: "permissions"),
        SettingsSearchEntry(label: "Notifications", page: .permissions, anchor: "permissions"),
        SettingsSearchEntry(label: "Voice pipeline debug information", page: .developer, anchor: "debug"),
        SettingsSearchEntry(label: "On-device models", page: .developer, anchor: "downloads",
                            keywords: ["download"]),
    ]
}

struct SettingsSearchResults: View {
    @Environment(SettingsRouter.self) private var router

    private var hits: [SettingsSearchEntry] {
        SettingsSearchEntry.all.filter { $0.matches(router.query) && (!$0.devModeOnly || DevMode.shared.isOn) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.xxl + 2) {
                SettingsPageHeader(
                    title: "Results for “\(router.query)”",
                    summary: hits.count == 1 ? "1 setting" : "\(hits.count) settings"
                )
                VStack(alignment: .leading, spacing: Space.md) {
                    if hits.isEmpty {
                        Consequence("No setting matches. Try “voice”, “agent” or “knowledge base”.")
                    }
                    ForEach(hits) { hit in
                        Button {
                            router.open(hit.page, anchor: hit.anchor)
                        } label: {
                            HStack {
                                Text(hit.label).font(Typography.body)
                                Spacer()
                                Text(hit.page.title)
                                    .font(Typography.label)
                                    .foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .padding(.vertical, Space.xs)
                        if hit.id != hits.last?.id { Divider() }
                    }
                }
                .padding(Space.xxl)
                .frame(maxWidth: .infinity, alignment: .leading)
                .settingsGlassCard()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 30)
            .padding(.top, SettingsTitlebarFade.pageTop)
            .padding(.bottom, 30)
        }
    }
}
