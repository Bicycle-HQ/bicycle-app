import Base
import SwiftUI
import Work

/// Every edit goes back through `onEdit`, which re-checks the plan; Run is off while any problem remains.
struct WorkflowPlanSheet: View {
    let pending: PendingWorkflow
    let onEdit: (WorkflowPlan) -> Void
    let onRun: () -> Void
    let onCancel: () -> Void
    /// Nil hides the Save as row. Saving never runs the plan.
    var onSaveAs: ((String) -> Bool)?
    var savedNames: [String] = []
    var onLoad: ((String) -> Void)?
    var onDelete: ((String) -> Void)?

    @State private var saveName = ""
    @State private var replacing: String?
    @State private var saveNote: String?

    private var plan: WorkflowPlan { pending.plan }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxl) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: Space.xxl) {
                    if let input = pending.input { inputSection(input) }
                    stepsSection
                    if !plan.edges.isEmpty { edgesSection }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 420)
            if !pending.problems.isEmpty || !pending.refusals.isEmpty { problemsSection }
            if let onSaveAs { saveRow(onSaveAs) }
            buttons
        }
        .padding(Space.xxl)
        .frame(minWidth: 460, maxWidth: 600)
        .onAppear {
            AppModel.trace("workflow sheet shown steps=\(plan.steps.count) problems=\(pending.problems.count)")
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: Space.md) {
            VStack(alignment: .leading, spacing: Space.xs) {
                Text(plan.name.isEmpty ? "Workflow" : plan.name)
                    .font(Typography.paneTitle)
                Text("Nothing runs until you press Run. The plan is drawn on the whiteboard.")
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
            }
            if let onLoad, !savedNames.isEmpty {
                Spacer(minLength: Space.md)
                savedMenu(onLoad)
            }
        }
    }

    private func savedMenu(_ load: @escaping (String) -> Void) -> some View {
        Menu("Saved workflows") {
            ForEach(savedNames, id: \.self) { name in
                if let onDelete {
                    Menu(name) {
                        Button("Open") { load(name) }
                        Button("Delete", role: .destructive) { onDelete(name) }
                    }
                } else {
                    Button(name) { load(name) }
                }
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private func inputSection(_ input: String) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text("Input").font(Typography.body)
            Text(input)
                .font(Typography.label)
                .foregroundStyle(.secondary)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Steps

    private var stepsSection: some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            Text("Steps").font(Typography.body)
            ForEach(Array(plan.steps.enumerated()), id: \.element.id) { index, step in
                stepRow(step, number: index + 1)
            }
        }
    }

    private func stepRow(_ step: WorkflowStep, number: Int) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text("\(number). \(step.name)")
                .font(Typography.body)
            if !step.instruction.isEmpty {
                Text(step.instruction)
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            switch step.kind {
            case let .person(question):
                Label(question, systemImage: "person")
                    .font(Typography.label)
                    .fixedSize(horizontal: false, vertical: true)
            case let .agent(route):
                routePickers(step, route: route)
            }
        }
    }

    private func routePickers(_ step: WorkflowStep, route: BackgroundRouteRequest) -> some View {
        HStack(spacing: Space.md) {
            Picker("Agent", selection: harnessBinding(step, route: route)) {
                Text("Bicycle picks").tag("")
                ForEach(Self.harnesses(including: route.harness), id: \.self) { id in
                    Text(HarnessRegistry.current.displayName(for: id)).tag(id.rawValue)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(maxWidth: 130)

            Picker("Model", selection: modelBinding(step, route: route)) {
                Text("Bicycle picks").tag("")
                if let unknown = step.unknownModel {
                    Text("\(unknown) (unknown)").tag(Self.unknownTag)
                }
                ForEach(Self.models(for: route), id: \.id) { model in
                    Text(model.displayName).tag(model.id)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(maxWidth: 220)

            Picker("Reasoning effort", selection: effortBinding(step, route: route)) {
                Text("Bicycle picks").tag("")
                ForEach(Self.efforts(for: route), id: \.self) { level in
                    Text(level.displayName).tag(level.rawValue)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(maxWidth: 140)
        }
    }

    // MARK: - Edges

    private var edgesSection: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            Text("Order").font(Typography.body)
            ForEach(Array(plan.edges.enumerated()), id: \.offset) { index, edge in
                HStack(spacing: Space.md) {
                    Text(Self.describe(edge, in: plan))
                        .font(Typography.label)
                        .fixedSize(horizontal: false, vertical: true)
                    if edge.isLoop {
                        Spacer(minLength: Space.md)
                        capStepper(index: index, edge: edge)
                    }
                }
            }
        }
    }

    /// Canvas never fills in a missing cap: the first press sets 1.
    private func capStepper(index: Int, edge: WorkflowEdge) -> some View {
        Stepper {
            Text(edge.cap.map { "at most \($0) round\($0 == 1 ? "" : "s")" } ?? "needs a cap")
                .font(Typography.label)
                .foregroundStyle(edge.cap == nil ? Color.red : Color.primary)
        } onIncrement: {
            setCap(index, to: (edge.cap ?? 0) + 1)
        } onDecrement: {
            guard let cap = edge.cap, cap > 1 else { return }
            setCap(index, to: cap - 1)
        }
        .fixedSize()
    }

    // MARK: - Problems, saving, buttons

    private var problemsSection: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            ForEach(pending.problems, id: \.self) { problem in
                Text(problem)
                    .font(Typography.label)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(pending.refusals, id: \.self) { refusal in
                Text(refusal)
                    .font(Typography.label)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func saveRow(_ save: @escaping (String) -> Bool) -> some View {
        let name = saveName.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.md) {
                TextField("Save as…", text: $saveName)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: saveName) { replacing = nil; saveNote = nil }
                if let existing = replacing {
                    Button("Replace") { finishSave(existing, save) }
                    Button("Keep") { replacing = nil }
                } else {
                    Button("Save") {
                        if let existing = savedNames.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
                            replacing = existing
                        } else {
                            finishSave(name, save)
                        }
                    }
                    .disabled(name.isEmpty)
                }
            }
            if let existing = replacing {
                Text("\u{201C}\(existing)\u{201D} is already saved. Replace it with this plan?")
                    .font(Typography.label)
                    .foregroundStyle(.orange)
            } else if let saveNote {
                Text(saveNote)
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func finishSave(_ name: String, _ save: (String) -> Bool) {
        replacing = nil
        saveNote = save(name) ? "Saved as \u{201C}\(name)\u{201D}." : "Couldn't save it."
    }

    private var buttons: some View {
        HStack(spacing: Space.xl) {
            Spacer()
            Button("Cancel", action: onCancel)
                .keyboardShortcut(.cancelAction)
            Button("Run", action: onRun)
                .keyboardShortcut(.defaultAction)
                .disabled(!pending.canRun)
        }
    }

    // MARK: - Edits

    private func edit(_ change: (inout WorkflowPlan) -> Void) {
        var next = plan
        change(&next)
        onEdit(next)
    }

    private func setRoute(_ stepID: String, _ route: BackgroundRouteRequest, clearUnknown: Bool) {
        edit { plan in
            guard let index = plan.steps.firstIndex(where: { $0.id == stepID }) else { return }
            plan.steps[index].kind = .agent(route: route)
            if clearUnknown { plan.steps[index].unknownModel = nil }
        }
    }

    private func setCap(_ index: Int, to cap: Int) {
        edit { plan in
            guard plan.edges.indices.contains(index) else { return }
            plan.edges[index].cap = cap
        }
    }

    /// A harness that does not run the chosen model drops the model and any effort the pair does not take.
    private func harnessBinding(_ step: WorkflowStep, route: BackgroundRouteRequest) -> Binding<String> {
        Binding(
            get: { route.harness?.rawValue ?? "" },
            set: { raw in
                let harness = raw.isEmpty ? nil : HarnessID(rawValue: raw)
                let model = route.model.flatMap { harness == nil || $0.harness == harness ? $0 : nil }
                let next = BackgroundRouteRequest(harness: harness, model: model)
                setRoute(step.id, Self.keepingEffort(route.effort, in: next), clearUnknown: false)
            })
    }

    private func modelBinding(_ step: WorkflowStep, route: BackgroundRouteRequest) -> Binding<String> {
        Binding(
            get: { route.model?.id ?? (step.unknownModel != nil ? Self.unknownTag : "") },
            set: { id in
                guard id != Self.unknownTag else { return }
                let model = id.isEmpty ? nil : BackgroundModelCatalog.model(id: id)
                let next = BackgroundRouteRequest(harness: model?.harness ?? route.harness, model: model)
                setRoute(step.id, Self.keepingEffort(route.effort, in: next), clearUnknown: true)
            })
    }

    private func effortBinding(_ step: WorkflowStep, route: BackgroundRouteRequest) -> Binding<String> {
        Binding(
            get: { route.effort?.rawValue ?? "" },
            set: { raw in
                let next = BackgroundRouteRequest(harness: route.harness, model: route.model,
                                                  effort: ReasoningEffort(rawValue: raw))
                setRoute(step.id, next, clearUnknown: false)
            })
    }

    // MARK: - Choices

    private static let unknownTag = "?unknown"

    private static func harnesses(including current: HarnessID?) -> [HarnessID] {
        let ids = HarnessRegistry.current.ids
        guard let current, !ids.contains(current) else { return ids }
        return ids + [current]
    }

    private static func models(for route: BackgroundRouteRequest) -> [BackgroundModel] {
        var models = (route.harness.map { BackgroundModelCatalog.models(for: $0) }
            ?? BackgroundModelCatalog.models.filter(\.isDispatchSupported))
            .filter { RouteLaunchCheck.offers($0.harness, model: $0.id) }
        if let current = route.model, !models.contains(current) { models.append(current) }
        return models
    }

    private static func efforts(for route: BackgroundRouteRequest) -> [ReasoningEffort] {
        var offered: [ReasoningEffort] = [.low, .medium, .high, .xhigh]
        if let harness = route.resolvedHarness, let adapter = HarnessRegistry.current.adapter(for: harness) {
            offered = adapter.reasoningEfforts(model: route.model?.id).filter { $0 != .modelDefault }
        }
        if let current = route.effort, !offered.contains(current) { offered.append(current) }
        return offered
    }

    private static func keepingEffort(_ effort: ReasoningEffort?, in next: BackgroundRouteRequest)
        -> BackgroundRouteRequest {
        guard let effort, efforts(for: next).contains(effort) else { return next }
        return BackgroundRouteRequest(harness: next.harness, model: next.model, effort: effort)
    }

    static func describe(_ edge: WorkflowEdge, in plan: WorkflowPlan) -> String {
        let from = plan.step(edge.from)?.name ?? edge.from
        let to = plan.step(edge.to)?.name ?? edge.to
        let verdict = edge.verdict == .revise ? "revise" : "approved"
        switch edge.kind {
        case .next: return "\(from) → \(to)"
        case .when: return "\(from), if \(verdict) → \(to)"
        case .loop: return "\(from), if \(verdict) → back to \(to)"
        }
    }
}
