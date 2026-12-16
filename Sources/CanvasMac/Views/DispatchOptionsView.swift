import SwiftUI
import Base
import Runtime
import Work

/// Every control opens on the Settings default and governs that run. What is offered comes from the harness adapter, since the CLIs' efforts differ.
struct DispatchOptionsView: View {

    let verb: LookupVerb
    let brief: String
    /// 1 shows no row.
    let iterations: Int
    let operationID: UUID
    let routingMode: BackgroundModelRoutingMode
    let onConfirm: (UUID, DispatchChoice) -> Void
    let onCancel: () -> Void
    /// A spoken yes sends what the sheet shows.
    let onSelectionChange: (DispatchChoice) -> Void

    @State private var model: String
    @State private var effort: ReasoningEffort
    @State private var permissionMode: BackgroundPermissionMode
    @State private var codexSandbox: CodexSandboxMode

    /// Seeded in `init`, never in `body`: @State written in a body resets on redraw.
    init(verb: LookupVerb, brief: String, iterations: Int = 1, operationID: UUID, defaults: DispatchChoice,
         routingMode: BackgroundModelRoutingMode = .manual,
         onConfirm: @escaping (UUID, DispatchChoice) -> Void, onCancel: @escaping () -> Void,
         onSelectionChange: @escaping (DispatchChoice) -> Void = { _ in }) {
        self.onSelectionChange = onSelectionChange
        self.verb = verb
        self.brief = brief
        self.iterations = iterations
        self.operationID = operationID
        self.routingMode = routingMode
        self.onConfirm = onConfirm
        self.onCancel = onCancel
        // A saved model this account cannot run opens on the first one it can.
        let model = RouteLaunchCheck.offers(verb, model: defaults.model)
            ? defaults.model : Self.offeredModels(verb).first?.id ?? defaults.model
        _model = State(initialValue: model)
        _effort = State(initialValue: HarnessRegistry.current.adapter(for: verb)?
            .compatibleEffort(defaults.effort, model: model) ?? .modelDefault)
        _permissionMode = State(initialValue: defaults.permissionMode)
        _codexSandbox = State(initialValue: defaults.codexSandbox)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxl) {
            header
            briefLine
            if iterations > 1 {
                Label("× \(iterations) iterations", systemImage: "repeat")
                    .font(Typography.body)
            }
            routingSection
            permissionSection
            buttons
        }
        .padding(Space.xxl)
        // Capped: a sheet cannot be wider than its window, and a wide permission row clipped it.
        .frame(minWidth: 420, maxWidth: 560)
        .onAppear {
            // Traces what the sheet was shown before anyone touched it.
            AppModel.trace("dispatch options shown: verb=\(verb.rawValue) defaults"
                           + " model=\(model) effort=\(effort.rawValue)"
                           + " permission=\(governanceTraceValue)")
        }
        .onAppear { onSelectionChange(selection) }
        .onChange(of: selection) { _, chosen in onSelectionChange(chosen) }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text("Send to \(agentName)")
                .font(Typography.paneTitle)
            Text("These apply to this task only. The defaults are in Settings.")
                .font(Typography.label)
                .foregroundStyle(.secondary)
        }
    }

    /// Two lines max: a long spoken brief would push the buttons off screen.
    private var briefLine: some View {
        Text(brief)
            .font(Typography.body)
            .foregroundStyle(.secondary)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var modelSection: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text("Model")
                .font(Typography.body)
            Picker("Model", selection: $model) {
                ForEach(modelChoices, id: \.0) { id, label in
                    Text(label).tag(id)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .onChange(of: model) { _, selectedModel in
                effort = adapter?.compatibleEffort(effort, model: selectedModel) ?? .modelDefault
            }
        }
    }

    @ViewBuilder
    private var routingSection: some View {
        if routingMode == .automatic {
            VStack(alignment: .leading, spacing: Space.xs) {
                Text("Model and reasoning")
                    .font(Typography.body)
                Label("Bicycle will select a compatible model and reasoning effort for this task.",
                      systemImage: "sparkles")
                    .font(Typography.body)
                    .foregroundStyle(.secondary)
                Text("If automatic selection is unavailable or uncertain, Bicycle uses your saved manual defaults.")
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
            }
        } else {
            if capabilities?.modelSelection == true {
                modelSection
            }
            if (adapter?.reasoningEfforts(model: model).count ?? 0) > 1 {
                effortSection
            }
        }
    }

    private var effortSection: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text("Reasoning effort")
                .font(Typography.body)
            Picker("Reasoning effort", selection: $effort) {
                ForEach(adapter?.reasoningEfforts(model: model) ?? [.modelDefault], id: \.self) { level in
                    Text(level.displayName).tag(level)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            Text(effort.consequence)
                .font(Typography.label)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Claude answers with a prompt policy, Codex with a sandbox (codex `exec` has no permission channel); neither shows no picker.
    @ViewBuilder
    private var permissionSection: some View {
        switch capabilities?.governance ?? Governance.none {
        case .none:
            if let added = CustomAgents.agent(for: verb), !added.editsAllowed {
                Text("\(added.name) can read files but not change them. You can allow file edits in Settings.")
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .sandbox:
            VStack(alignment: .leading, spacing: Space.xs) {
                Text("Sandbox")
                    .font(Typography.body)
                Picker("Sandbox", selection: $codexSandbox) {
                    ForEach(CodexSandboxMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                Text(codexSandbox.consequence)
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .permissionMode:
            VStack(alignment: .leading, spacing: Space.xs) {
                Text("Permission")
                    .font(Typography.body)
                Picker("Permission", selection: $permissionMode) {
                    ForEach(BackgroundPermissionMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                Text(permissionMode.consequence)
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var buttons: some View {
        HStack(spacing: Space.xl) {
            Spacer()
            Button("Cancel", action: onCancel)
                .keyboardShortcut(.cancelAction)
            Button("Send") { onConfirm(operationID, selection) }
            .keyboardShortcut(.defaultAction)
        }
    }

    private var selection: DispatchChoice {
        DispatchChoice(model: model, effort: effort, permissionMode: permissionMode, codexSandbox: codexSandbox)
    }

    private var adapter: (any HarnessAdapter)? { HarnessRegistry.current.adapter(for: verb) }
    private var capabilities: HarnessCapabilities? { adapter?.capabilities }
    private var agentName: String { verb.displayName }

    private var governanceTraceValue: String {
        switch capabilities?.governance ?? Governance.none {
        case .none: return "none"
        case .sandbox: return codexSandbox.rawValue
        case .permissionMode: return permissionMode.rawValue
        }
    }

    /// Includes the Settings value when it is not a preset, or a custom model id opens with nothing selected.
    private var modelChoices: [(String, String)] {
        let offered = Self.offeredModels(verb).map { ($0.id, $0.name) }
        guard !offered.contains(where: { $0.0 == model }), RouteLaunchCheck.offers(verb, model: model) else { return offered }
        return offered + [(model, model)]
    }

    private static func offeredModels(_ verb: LookupVerb) -> [(id: String, name: String)] {
        (HarnessRegistry.current.adapter(for: verb)?.dispatchModels ?? []).filter {
            RouteLaunchCheck.offers(verb, model: $0.id)
        }
    }
}

#Preview {
    DispatchOptionsView(
        verb: HarnessRegistry.current.defaultID,
        brief: "which files call ProcessRunner?",
        operationID: UUID(),
        defaults: VoiceTuningSettings(firstChunkCharacters: 80).dispatchDefaults(for: HarnessRegistry.current.defaultID),
        onConfirm: { _, _ in },
        onCancel: {}
    )
}
