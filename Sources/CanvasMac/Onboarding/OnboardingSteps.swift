import AppKit
import Base
import Decide
import Stage
import Runtime
import SwiftUI
import Work

struct OnboardingStepBody: View {
    @Bindable var flow: OnboardingFlow
    @Environment(\.cardPalette) private var palette
    @State private var showAgentLog = false
    @State private var showManualInstall = false
    @State private var showsEndpointForm = false

    var body: some View {
        switch flow.current {
        case .agents: agents
        case .mode: mode
        case .board: board
        }
    }

    // MARK: - Agents

    private var agents: some View {
        VStack(alignment: .leading, spacing: 12) {
            RideHeading(eyebrow: "Agents", title: "Your coding agents",
                        lead: noAgentsFound ? OnboardingVoice.Line.agentsNone.text
                            : OnboardingVoice.Line.agentsChecking.text)
            if !noAgentsFound { howItWorks }
            VStack(spacing: 8) {
                ForEach(OnboardingAgent.all) { agentRow($0) }
            }
            if noAgentsFound {
                manualInstall
            }
            HStack(spacing: 10) {
                if noAgentsFound {
                    Button("Refresh") { Task { await flow.detectAgents(reporting: true) } }
                        .buttonStyle(RideButtonStyle(kind: .primary))
                } else {
                    Button("Check again") { Task { await flow.detectAgents(reporting: true) } }
                        .buttonStyle(RideButtonStyle(small: true))
                }
                Button {
                    flow.agentsTouched = true
                    withAnimation(.easeOut(duration: 0.15)) { showAgentLog.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .rotationEffect(.degrees(showAgentLog ? 90 : 0))
                        Text("Show what Bicycle ran")
                    }
                }
                .buttonStyle(RideButtonStyle(kind: .ghost, small: true))
            }
            if showAgentLog {
                if flow.logs[.agents]?.isEmpty == false {
                    RideLog(text: flow.logs[.agents])
                } else {
                    Text("Nothing run yet.").font(RideFont.sans(12)).foregroundStyle(palette.muted)
                }
            }
        }
    }

    private var manualInstall: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                let opening = !showManualInstall
                withAnimation(.easeOut(duration: 0.15)) { showManualInstall.toggle() }
                if opening { flow.manualInstallOpened() } else { flow.agentsTouched = true }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(showManualInstall ? 90 : 0))
                    Text("Install it yourself")
                }
            }
            .buttonStyle(RideButtonStyle(kind: .ghost, small: true))
            if showManualInstall {
                ForEach(OnboardingAgent.all) { agent in
                    HStack(spacing: 8) {
                        Text(agent.name).font(RideFont.sans(12, .semibold)).foregroundStyle(palette.ink)
                            .frame(width: 80, alignment: .leading)
                        Text(agent.installCommand).font(RideFont.mono(11)).foregroundStyle(palette.body)
                            .textSelection(.enabled)
                            .lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 4)
                        Button("Copy") {
                            flow.agentsTouched = true
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(agent.installCommand, forType: .string)
                        }
                        .buttonStyle(RideButtonStyle(kind: .ghost, small: true))
                    }
                }
            }
        }
    }

    private var noAgentsFound: Bool {
        !flow.installs.isEmpty && !flow.installs.values.contains(.checking) && flow.installedAgents.isEmpty
    }

    private var howItWorks: some View {
        HStack(alignment: .top, spacing: 12) {
            howStep(1, "Bicycle checks", "each agent: is it installed, is it signed in.")
            howStep(2, "Sign in", "opens that agent's own login in Terminal. Bicycle never sees your password.")
            howStep(3, "Back here,", "the row turns green on its own once you finish.")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.blueSoft.opacity(0.6), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func howStep(_ number: Int, _ lead: String, _ rest: String) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Text("\(number)")
                .font(RideFont.sans(11, .bold))
                .foregroundStyle(palette.onBlue)
                .frame(width: 18, height: 18)
                .background(palette.blue, in: Circle())
            (Text(lead).fontWeight(.semibold).foregroundStyle(palette.ink) + Text(" " + rest))
                .font(RideFont.sans(12))
                .foregroundStyle(palette.body)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private enum AgentStatus { case checking, installing, needsNode, missing, checkingSignIn, signIn, waiting, ready }

    private func status(of agent: OnboardingAgent) -> AgentStatus {
        switch flow.installs[agent.id] ?? .checking {
        case .checking: return .checking
        case .installing: return .installing
        case .needsNode: return .needsNode
        case .missing, .failed: return .missing
        case .installed:
            switch flow.auth[agent.id] ?? .unknown {
            case .signedIn: return .ready
            case .checking, .unknown: return .checkingSignIn
            case .waiting: return .waiting
            case .signedOut: return .signIn
            }
        }
    }

    private func agentRow(_ agent: OnboardingAgent) -> some View {
        let state = status(of: agent)
        let ready = state == .ready
        return HStack(spacing: 10) {
            AgentLogoTile(harness: agent.id)
            VStack(alignment: .leading, spacing: 2) {
                Text(agent.name).font(RideFont.sans(14, .semibold)).foregroundStyle(palette.ink).lineLimit(1)
                agentDetail(agent, state)
                    .font(RideFont.sans(12)).foregroundStyle(palette.muted)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            agentTrack(agent, state)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ready ? palette.greenSoft : cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(ready ? palette.green.opacity(0.55) : palette.line, lineWidth: ready ? 1.5 : 1))
    }

    private func agentDetail(_ agent: OnboardingAgent, _ state: AgentStatus) -> Text {
        switch flow.installs[agent.id] {
        case .needsNode?: return Text("Needs Node.js")
        case let .failed(reason)?: return Text(reason)
        default: break
        }
        if state == .ready { return Text("Signed in with \(agent.account)") }
        return Text("Signs in with \(agent.account) · opens ")
            + Text(OnboardingFlow.loginCommand(agent.id)).font(RideFont.mono(11))
            + Text(" in Terminal")
    }

    @ViewBuilder
    private func agentTrack(_ agent: OnboardingAgent, _ state: AgentStatus) -> some View {
        HStack(spacing: 6) {
            switch state {
            case .checking:
                trackStep("Checking…", .busy)
            case .installing:
                trackStep("Installing…", .busy)
            case .needsNode:
                website(agent)
                trackStep("Installed", .todo)
            case .missing:
                Button("Download for me") { flow.install(agent) }
                    .buttonStyle(RideButtonStyle(small: true))
                trackStep("Installed", .todo)
            default:
                trackStep("✓ Installed", .done)
            }
            Image(systemName: "arrow.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(palette.muted.opacity(0.7))
            switch state {
            case .ready:
                trackStep("✓ Signed in", .done)
            case .waiting:
                trackStep("Waiting for Terminal…", .busy)
                    .onTapGesture { flow.signIn(agent) }
                    .help("Opens the sign-in in Terminal again")
            case .signIn:
                Button("Sign in") { flow.signIn(agent) }
                    .buttonStyle(RideButtonStyle(kind: .primary, small: true))
            case .checkingSignIn:
                trackStep("Checking…", .busy)
            default:
                trackStep("Signed in", .todo)
            }
        }
        .fixedSize()
    }

    private enum TrackTone { case done, todo, busy }

    private func trackStep(_ text: String, _ tone: TrackTone) -> some View {
        let ink: Color = switch tone {
        case .done: palette.green
        case .todo: palette.muted.opacity(0.75)
        case .busy: palette.blue
        }
        return Text(text)
            .font(RideFont.sans(12, tone == .todo ? .regular : .semibold))
            .foregroundStyle(ink)
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tone == .done ? palette.greenSoft : tone == .busy ? palette.blueSoft : .clear,
                        in: Capsule())
            .overlay(Capsule().strokeBorder(tone == .todo ? palette.line : .clear,
                                            style: StrokeStyle(lineWidth: 1, dash: [3, 2])))
    }

    private func website(_ agent: OnboardingAgent) -> some View {
        Button("Website ↗") { NSWorkspace.shared.open(agent.website) }
            .buttonStyle(RideButtonStyle(kind: .ghost, small: true))
    }

    // MARK: - Mode

    private var mode: some View {
        VStack(alignment: .leading, spacing: 12) {
            RideHeading(eyebrow: "Mode", title: OnboardingVoice.Line.modeAsk.text,
                        lead: OnboardingVoice.Line.modeSettings.text)
            HStack(alignment: .top, spacing: 10) {
                modeCard(.fast, "Cloud", symbol: "cloud.fill", tint: ModeTint.fast, line: .modeFast,
                         tag: ("sparkles", "Best experience"), badge: "Recommended") {
                    fastSignIn
                }
                modeCard(.local, "Local", symbol: "laptopcomputer", tint: ModeTint.local, line: .modeLocal,
                         tag: ("lock.fill", "Local first · private")) {
                    localFooter
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            // Room for the Recommended ribbon on the first card's top edge.
            .padding(.top, 4)
            .animation(.easeOut(duration: 0.25), value: flow.voice.playingID)
            LegalAgreementLine()
                .font(RideFont.sans(11))
                .foregroundStyle(palette.muted)
            if flow.mode == .local {
                localBox
            } else if flow.showsEmailSignIn, !BicycleAccount.shared.isSignedIn {
                emailSignIn(flow.bicycle)
            }
        }
    }

    @ViewBuilder
    private var fastSignIn: some View {
        let model = flow.bicycle
        if BicycleAccount.shared.isSignedIn {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text("✓ Signed in as")
                    Text(BicycleAccount.shared.email ?? "your account")
                        .lineLimit(1).truncationMode(.middle)
                }
                .font(RideFont.sans(12, .semibold))
                .foregroundStyle(palette.green)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(palette.greenSoft, in: Capsule())
                Button("Switch account") { flow.switchAccount() }
                    .buttonStyle(.plain)
                    .font(RideFont.sans(12))
                    .foregroundStyle(palette.blue)
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Button(model.busy ? "Waiting for browser…" : "Sign in with Google") {
                        flow.mode = .fast
                        flow.signInWithGoogle()
                    }
                    .buttonStyle(RideButtonStyle(kind: .primary, small: true))
                    .disabled(model.busy)
                    if !flow.showsEmailSignIn {
                        Button("or use email") {
                            flow.mode = .fast
                            flow.showsEmailSignIn = true
                        }
                        .buttonStyle(.plain)
                        .font(RideFont.sans(12))
                        .foregroundStyle(palette.blue)
                    }
                }
                if let note = model.note {
                    Text(note).font(RideFont.sans(11)).foregroundStyle(palette.muted)
                }
                if let error = model.error {
                    Text(error).font(RideFont.sans(11)).foregroundStyle(Color(hex: 0xc2412d))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder
    private var localFooter: some View {
        if flow.localDownloadsStarted, flow.mode == .local {
            let setup = flow.localSetup
            if setup.failure != nil {
                RidePill("Download failed", .warn)
            } else if setup.isReady {
                RidePill("✓ Models ready", .ok)
            } else {
                RidePill("Downloading · \(Int(setup.fraction * 100))%", .busy)
                    .monospacedDigit()
            }
        } else {
            Button("Download and set up models") { flow.chooseMode(.local) }
                .buttonStyle(RideButtonStyle(kind: .primary, small: true))
        }
    }

    /// None chosen beforehand.
    @ViewBuilder
    private var localBox: some View {
        VStack(alignment: .leading, spacing: 8) {
                boxTitle("Choose your local models", symbol: "laptopcomputer", ink: palette.green,
                         soft: palette.greenSoft)
                Text(OnboardingVoice.Line.modeChooseModels.text + " Nothing leaves this Mac. The downloads start "
                     + "when you continue.")
                    .font(RideFont.sans(13)).foregroundStyle(palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
                chooserSection("Listening", symbol: "ear", missing: flow.chosenListening == nil) {
                    ForEach(flow.listeningOptions) { option in
                        choiceRow(selected: flow.chosenListening == option.value, name: option.name,
                                  detail: option.detail) { flow.chosenListening = option.value }
                    }
                }
                chooserSection("Voice", symbol: "waveform", missing: flow.chosenVoice == nil) {
                    ForEach(flow.voiceOptions) { option in
                        choiceRow(selected: flow.chosenVoice == option.value, name: option.name,
                                  detail: option.detail) { flow.chosenVoice = option.value }
                    }
                }
                localThinking
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(palette.line, lineWidth: 1))
    }

    private func boxTitle(_ title: String, symbol: String, ink: Color, soft: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(ink)
                .frame(width: 26, height: 26)
                .background(soft, in: Circle())
            Text(title).font(RideFont.sans(14, .semibold)).foregroundStyle(palette.ink)
        }
    }

    private func modeCard(_ value: OnboardingFlow.Mode, _ title: String, symbol: String, tint: ModeTint,
                          line: OnboardingVoice.Line, tag: (String, String), badge: String? = nil,
                          @ViewBuilder footer: () -> some View) -> some View {
        let color = tint.color(palette.isDark)
        let detail = line.text
        let lit = flow.voice.playingID == line.id
        return tapCard(selected: flow.mode == value, height: 120, choose: { flow.chooseMode(value) }) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: symbol)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(color)
                        .frame(width: 32, height: 32)
                        .background(color.opacity(palette.isDark ? 0.22 : 0.14), in: Circle())
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(RideFont.sans(15, .semibold)).foregroundStyle(palette.ink).lineLimit(1)
                        HStack(spacing: 3) {
                            Image(systemName: tag.0).font(.system(size: 9, weight: .semibold))
                            Text(tag.1).lineLimit(1).minimumScaleFactor(0.85)
                        }
                        .font(RideFont.sans(11, .medium))
                        .foregroundStyle(color)
                    }
                }
                Text(detail)
                    .font(RideFont.sans(12))
                    .foregroundStyle(palette.body)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                footer()
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(color, lineWidth: 2.5).opacity(lit ? 1 : 0))
        .shadow(color: color.opacity(lit ? 0.35 : 0), radius: 12)
        .scaleEffect(lit ? 1.03 : 1)
        .accessibilityHint(detail)
        .overlay(alignment: .topTrailing) {
            if let badge {
                Text(badge.uppercased())
                    .font(RideFont.sans(10, .bold))
                    .tracking(0.6)
                    .foregroundStyle(palette.amberInk)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.isDark ? Color(hex: 0x3a2a12) : Color(hex: 0xfbecd3), in: Capsule())
                    .overlay(Capsule().strokeBorder(palette.amberInk.opacity(0.35), lineWidth: 1))
                    .offset(x: -10, y: -9)
                    .allowsHitTesting(false)
            }
        }
    }

    private func chooserSection(_ title: String, symbol: String, missing: Bool,
                                @ViewBuilder rows: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            chooserHeading(title, symbol: symbol, missing: missing)
            VStack(spacing: 0) { rows() }
                .background(palette.row, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(palette.line, lineWidth: 1))
        }
    }

    private func chooserHeading(_ title: String, symbol: String, missing: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 11, weight: .medium)).foregroundStyle(palette.muted)
            Text(title).font(RideFont.sans(13, .semibold)).foregroundStyle(palette.ink)
            if missing {
                Text("Choose one").font(RideFont.sans(11, .medium)).foregroundStyle(palette.amberInk)
            }
        }
    }

    private func tapCard(selected: Bool, height: CGFloat, choose: @escaping () -> Void,
                         @ViewBuilder content: () -> some View) -> some View {
        content()
            .padding(.horizontal, 12)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: height, maxHeight: .infinity, alignment: .topLeading)
            .background(selected ? palette.blueSoft : cardFill,
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(selected ? palette.blue : palette.line, lineWidth: selected ? 2 : 1))
            .contentShape(Rectangle())
            .onTapGesture(perform: choose)
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction(.default, choose)
    }

    @ViewBuilder
    private func emailSignIn(_ model: BicycleSignInModel) -> some View {
        @Bindable var model = model
        switch model.step {
        case .email:
            HStack(alignment: .bottom, spacing: 8) {
                RideField(label: "Email", placeholder: "you@example.com", text: $model.email)
                    .onSubmit { if model.emailIsPlausible { model.sendCode() } }
                Button("Send code") { model.sendCode() }
                    .buttonStyle(RideButtonStyle())
                    .disabled(model.busy || !model.emailIsPlausible)
            }
        case .code:
            HStack(alignment: .bottom, spacing: 8) {
                RideField(label: "Code sent to \(model.email.trimmingCharacters(in: .whitespacesAndNewlines))",
                          placeholder: "6-digit code", text: $model.code)
                    .frame(maxWidth: 260)
                    .onSubmit { if model.codeIsComplete { flow.verifyEmailCode() } }
                Button("Verify") { flow.verifyEmailCode() }
                    .buttonStyle(RideButtonStyle())
                    .disabled(model.busy || !model.codeIsComplete)
                Button("Use another email") { model.useAnotherEmail() }
                    .buttonStyle(RideButtonStyle(kind: .ghost, small: true))
            }
        }
    }

    // MARK: - First board

    private static let boardInfo = "A board holds one piece of work. It works in a folder, your workspace, "
        + "which Bicycle reads so you can ask about it out loud. Several boards can share one folder."

    private var board: some View {
        VStack(alignment: .leading, spacing: 12) {
            RideHeading(eyebrow: "Last stop", title: "Your first board",
                        lead: OnboardingVoice.Line.boardChoose.text,
                        info: Self.boardInfo, infoTitle: "What is a board?")
            if flow.mode == .local {
                localProgress
            }
            tourCard
            FirstBoardPicker(
                newSessionSelected: !flow.tourSelected && flow.chosenSession == nil && flow.folder.isEmpty,
                folderSelected: !flow.tourSelected && flow.chosenSession == nil && !flow.folder.isEmpty,
                folderDetail: flow.folder.isEmpty ? "Choose a folder Bicycle will work in"
                    : OnboardingFlow.tilde(flow.folder),
                folderHelp: flow.folder.isEmpty ? "" : "Click again to choose another folder",
                agents: flow.installedAgents.map(\.id),
                sessions: flow.sessions,
                selectedSession: flow.tourSelected ? nil : flow.chosenSession,
                onNewSession: {
                    flow.tourSelected = false
                    flow.chosenSession = nil
                    flow.folder = ""
                },
                onFolder: {
                    let selected = !flow.tourSelected && flow.chosenSession == nil && !flow.folder.isEmpty
                    if flow.folder.isEmpty || selected {
                        chooseFolder()
                    } else {
                        flow.tourSelected = false
                        flow.chosenSession = nil
                    }
                },
                onFilter: { flow.showSessions(of: $0) },
                onSession: {
                    flow.tourSelected = false
                    flow.chosenSession = $0
                }
            ) {
                if !flow.tourSelected, flow.chosenSession == nil {
                    RideField(label: "Board name", placeholder: "e.g. Checkout redesign", text: $flow.boardName)
                }
                if flow.tourSelected || flow.chosenSession == nil, flow.folder.isEmpty,
                   let error = flow.boardFolderError {
                    Text(error).font(RideFont.sans(13)).foregroundStyle(Color(hex: 0xc2412d))
                }
            }
            if !flow.tourSelected, let session = flow.chosenSession {
                Text("The board works in \(OnboardingFlow.tilde(session.cwd)) and its agent continues this session.")
                    .font(RideFont.sans(13)).foregroundStyle(palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 3) {
                summaryRow("Agent", flow.signedInAgents.map(\.name).joined(separator: ", "))
                summaryRow("Listening", flow.listeningSummary)
                summaryRow("Voice", flow.voiceSummary)
                summaryRow("Thinking", flow.thinkingSummary)
            }
            .font(RideFont.sans(13))
            .padding(.top, 4)
        }
    }

    @ViewBuilder
    private var localProgress: some View {
        let setup = flow.localSetup
        VStack(alignment: .leading, spacing: 6) {
            if let failure = setup.failure {
                Text(failure).font(RideFont.sans(13)).foregroundStyle(Color(hex: 0xc2412d))
                    .fixedSize(horizontal: false, vertical: true)
                Button("Try again") { flow.retryLocalSetup() }
                    .buttonStyle(RideButtonStyle(small: true))
            } else if setup.isReady {
                RidePill("Listening and voice ready", .ok)
            } else {
                ProgressView(value: setup.fraction)
                    .tint(palette.green)
                Text("Downloading \(setup.downloading.isEmpty ? "listening and voice" : setup.downloading)"
                     + " · \(Int(setup.fraction * 100))%. You can start when they finish.")
                    .font(RideFont.sans(12)).foregroundStyle(palette.muted)
                    .monospacedDigit()
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(palette.line, lineWidth: 1))
        .onChange(of: setup.isReady) { _, ready in flow.localSetupChanged(ready: ready, failed: false) }
        .onChange(of: setup.failure != nil) { _, failed in flow.localSetupChanged(ready: false, failed: failed) }
    }

    @ViewBuilder
    private var localThinking: some View {
        VStack(alignment: .leading, spacing: 6) {
            chooserHeading("Thinking", symbol: "sparkles", missing: flow.chosenModel == nil)
            if flow.noModelFound {
                Text(OnboardingVoice.Line.modeNoModel.text)
                    .font(RideFont.sans(12)).foregroundStyle(palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if flow.scanning {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Looking for Ollama, mlx-lm and llama-server…")
                        .font(RideFont.sans(12)).foregroundStyle(palette.muted)
                }
            } else if flow.noModelFound {
                endpointForm
            } else {
                VStack(spacing: 0) {
                    ForEach(flow.localModels) { model in
                        choiceRow(selected: flow.chosenModelID == model.id, name: model.name,
                                  detail: model.detail) { flow.choose(model) }
                    }
                    if let custom = flow.customEndpoint {
                        choiceRow(selected: flow.chosenModelID == OnboardingFlow.customID, name: custom.name,
                                  detail: custom.baseURL) { flow.chooseCustomEndpoint() }
                    }
                }
                .background(palette.row, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(palette.line, lineWidth: 1))
                DisclosureGroup(isExpanded: $showsEndpointForm) {
                    endpointForm.padding(.top, 8)
                } label: {
                    Text("Add an OpenAI-compatible endpoint").font(RideFont.sans(13)).foregroundStyle(palette.blue)
                }
                .tint(palette.blue)
            }
            if !flow.scanning {
                Button("Look again") { flow.lookAgain() }
                    .buttonStyle(RideButtonStyle(kind: .ghost, small: true))
            }
            if let error = flow.endpointError {
                Text(error).font(RideFont.sans(13)).foregroundStyle(Color(hex: 0xc2412d))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func choiceRow(selected: Bool, name: String, detail: String,
                           choose: @escaping () -> Void) -> some View {
        Button(action: choose) {
            HStack(spacing: 12) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? palette.blue : palette.muted)
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).font(RideFont.sans(14)).foregroundStyle(palette.ink)
                    Text(detail).font(RideFont.sans(12)).foregroundStyle(palette.muted)
                }
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Saved only once Test passes.
    private var endpointForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            RideField(label: "Base URL", placeholder: "http://localhost:11434/v1", text: $flow.endpointURL)
            RideField(label: "Model", placeholder: "whatever your host calls it", text: $flow.endpointModel)
            RideField(label: "API key", placeholder: "optional for localhost", text: $flow.endpointKey, secure: true)
            Button(flow.testingEndpoint ? "Testing…" : "Test and use") { flow.testAndUseEndpoint() }
                .buttonStyle(RideButtonStyle(small: true))
                .disabled(flow.testingEndpoint || flow.endpointURL.isEmpty || flow.endpointModel.isEmpty)
            if let result = flow.endpointResult {
                if result.passed {
                    RidePill(result.conversation.message, .ok)
                } else {
                    Text(result.conversation.message).font(RideFont.sans(13)).foregroundStyle(palette.amberInk)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let line = result.decisionsLine {
                    Text(line).font(RideFont.sans(12)).foregroundStyle(palette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var tourCard: some View {
        FirstBoardCard(selected: flow.tourSelected, height: 64, choose: { flow.tourSelected = true }) {
            FirstBoardActionBody(symbol: "play.circle", title: "Take a 5 min tour",
                                 detail: "Bicycle shows you around by voice, on your own work")
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var cardFill: Color { palette.cardFill }

    private func summaryRow(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(palette.muted).frame(width: 110, alignment: .leading)
            Text(value.isEmpty ? "—" : value).foregroundStyle(palette.ink)
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        if !flow.folder.isEmpty { panel.directoryURL = URL(fileURLWithPath: flow.folder) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        flow.folder = url.path
        flow.chosenSession = nil
        flow.tourSelected = false
    }
}

private struct AgentLogoTile: View {
    let harness: HarnessID
    @Environment(\.cardPalette) private var palette

    var body: some View {
        let tint = AgentMark.tint(harness, palette)
        Group {
            if let logo = AgentLogo.image(harness) {
                Image(nsImage: logo)
                    .resizable()
                    .renderingMode(.template)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 18, height: 18)
            } else {
                let name = OnboardingAgent.all.first { $0.id == harness }?.name ?? harness.rawValue
                Text(String(name.prefix(1))).font(RideFont.sans(15, .semibold))
            }
        }
        .foregroundStyle(tint)
        .frame(width: 34, height: 34)
        .background(palette.isDark ? Color.white.opacity(0.1) : .white,
                    in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(palette.line, lineWidth: 1))
    }
}

private struct ModeTint {
    let light: Color
    let dark: Color

    func color(_ isDark: Bool) -> Color { isDark ? dark : light }

    static let fast = ModeTint(light: Color(hex: 0xd9590b), dark: Color(hex: 0xffa463))
    static let local = ModeTint(light: Color(hex: 0x1d7a46), dark: Color(hex: 0x8fe0a8))
}
