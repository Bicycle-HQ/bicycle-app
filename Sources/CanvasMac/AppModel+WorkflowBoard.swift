import Base
import Foundation
import Observation
import Stage
import Whiteboard
import Work

// A plan compiled from the person's own drawing is not drawn again: their boxes are lit instead.

struct WorkflowBoardMarks {
    let boardID: UUID
    /// nil while the plan is on the sheet.
    var workflowID: UUID?
    var boxes: [String: String]
    /// Empty for the person's own drawing, whose arrows are left alone.
    var arrows: [Int: String]
    /// False: the boxes are the person's, so Cancel restores `originalStyles` instead of deleting.
    let drawn: Bool
    var originalStyles: [String: CanvasObject.Style]
    var endPosted = false
}

extension AppModel {

    // MARK: - The plan sheet

    func drawPendingWorkflow() {
        guard let pending = pendingWorkflow,
              let coordinator = canvasRegistry.coordinator(for: pending.boardID) else { return }
        let plan = pending.plan
        if pending.source.drawing != nil {
            let boxes = Self.personBoxes(for: plan, in: coordinator)
            var marks = WorkflowBoardMarks(boardID: pending.boardID, boxes: boxes, arrows: [:], drawn: false,
                                           originalStyles: [:])
            for (_, id) in boxes { marks.originalStyles[id] = coordinator.document[id]?.style }
            pendingWorkflowMarks = marks
            restyle(Dictionary(uniqueKeysWithValues: boxes.values.map { ($0, BoxLook.planned) }),
                    focus: Array(boxes.values), on: coordinator)
            AppModel.trace("workflow board: lit the person's boxes matched=\(boxes.count)/\(plan.steps.count)")
            return
        }
        let prefix = "wf-" + pending.id.uuidString.prefix(8).lowercased()
        let boxes = Dictionary(plan.steps.map { ($0.id, "\(prefix)-\($0.id)") }, uniquingKeysWith: { first, _ in first })
        var ops = plan.steps.map { step in
            DrawOperation(op: DrawOperation.createNode, id: "\(prefix)-\(step.id)", label: Self.boxLabel(step))
        }
        var arrows: [Int: String] = [:]
        for (index, edge) in plan.edges.enumerated() {
            guard let from = boxes[edge.from], let to = boxes[edge.to] else { continue }
            ops.append(DrawOperation(op: DrawOperation.connect, label: Self.arrowLabel(edge), from: from, to: to))
            arrows[index] = DrawPlanner.edgeID(from: from, to: to)
        }
        let drawPlan = DrawPlanner.plan(ops, in: coordinator.document, layout: LayeredLayout())
        guard !drawPlan.writes.isEmpty, case .applied = coordinator.applyModelWriteBatch(drawPlan.writes) else {
            AppModel.trace("workflow board: plan not drawn skipped=\(drawPlan.skipped.joined(separator: "; "))")
            return
        }
        pendingWorkflowMarks = WorkflowBoardMarks(boardID: pending.boardID, boxes: boxes, arrows: arrows,
                                                  drawn: true, originalStyles: [:])
        AppModel.trace("workflow board: plan drawn boxes=\(boxes.count) arrows=\(arrows.count)")
    }

    func relabelPendingWorkflow() {
        guard let plan = pendingWorkflow?.plan, let marks = pendingWorkflowMarks, marks.drawn,
              let coordinator = canvasRegistry.coordinator(for: marks.boardID) else { return }
        var writes: [CanvasWrite] = []
        for step in plan.steps {
            guard let id = marks.boxes[step.id], let object = coordinator.document[id] else { continue }
            let label = Self.boxLabel(step)
            guard object.label != label else { continue }
            var next = object
            next.label = label
            writes.append(CanvasWrite(op: .update(next), baseRevision: object.revision, author: .model))
        }
        for (index, id) in marks.arrows where index < plan.edges.count {
            guard let object = coordinator.document[id], var edge = object.edge else { continue }
            let label = Self.arrowLabel(plan.edges[index])
            guard edge.edgeLabel != label else { continue }
            edge.edgeLabel = label
            var next = object
            next.edge = edge
            writes.append(CanvasWrite(op: .update(next), baseRevision: object.revision, author: .model))
        }
        guard !writes.isEmpty else { return }
        coordinator.applyModelWriteBatch(writes, focus: [])
    }

    func removePendingWorkflowMarks() {
        guard let marks = pendingWorkflowMarks else { return }
        pendingWorkflowMarks = nil
        guard let coordinator = canvasRegistry.coordinator(for: marks.boardID) else { return }
        if marks.drawn {
            let ops = marks.boxes.values.sorted()
                .filter { coordinator.document[$0] != nil }
                .map { DrawOperation(op: DrawOperation.delete, id: $0) }
            let drawPlan = DrawPlanner.plan(ops, in: coordinator.document, layout: LayeredLayout())
            if !drawPlan.writes.isEmpty { coordinator.applyModelWriteBatch(drawPlan.writes, focus: []) }
            AppModel.trace("workflow board: plan drawing removed boxes=\(ops.count)")
        } else {
            let looks = marks.originalStyles.mapValues { BoxLook(stroke: $0.stroke, fill: $0.fill) }
            restyle(looks, focus: [], on: coordinator)
            AppModel.trace("workflow board: the person's boxes restored count=\(looks.count)")
        }
    }

    /// Marks are set even with no boxes, so step titles and the end island do not depend on the drawing.
    func pendingWorkflowStarted(boardID: UUID) {
        var marks = pendingWorkflowMarks
            ?? WorkflowBoardMarks(boardID: boardID, boxes: [:], arrows: [:], drawn: true, originalStyles: [:])
        pendingWorkflowMarks = nil
        marks.workflowID = workflowRunner.workflowID
        runningWorkflowMarks = marks
        workflowRunChanged()
    }

    func workflowBoardRegistered(_ boardID: UUID) {
        guard runningWorkflowMarks?.boardID == boardID else { return }
        AppModel.trace("workflow board: catch-up on register board=\(boardID.uuidString.prefix(8))")
        workflowRunChanged()
    }

    // MARK: - While it runs

    func workflowRunChanged() {
        decisionWorkflowChanged()
        guard var marks = runningWorkflowMarks, let workflowID = marks.workflowID,
              workflowRunner.workflowID == workflowID else { return }
        let coordinator = canvasRegistry.coordinator(for: marks.boardID)
        if let coordinator {
            lightSteps(marks, on: coordinator)
            retitleStepIslands(on: coordinator)
        }
        if workflowRunner.outcome != nil {
            // With no canvas open the end waits for `workflowBoardRegistered`.
            if !marks.endPosted, let coordinator {
                postWorkflowEnd(on: coordinator)
                marks.endPosted = true
                runningWorkflowMarks = marks
            }
            return
        }
        armWorkflowObservation()
    }

    /// Once: a catch-up pass while a wait is armed does not start a second.
    private func armWorkflowObservation() {
        guard !workflowObservationArmed else { return }
        workflowObservationArmed = true
        withObservationTracking {
            _ = workflowRunner.steps
            _ = workflowRunner.outcome
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.workflowObservationArmed = false
                self?.workflowRunChanged()
            }
        }
    }

    private func lightSteps(_ marks: WorkflowBoardMarks, on coordinator: BoardCanvasCoordinator) {
        var looks: [String: BoxLook] = [:]
        var running: [String] = []
        for (stepID, objectID) in marks.boxes {
            guard let state = workflowRunner.steps[stepID] else { continue }
            looks[objectID] = BoxLook(state.status)
            if state.status == .running || state.status == .asking { running.append(objectID) }
        }
        restyle(looks, focus: running.sorted(), on: coordinator)
    }

    private func retitleStepIslands(on coordinator: BoardCanvasCoordinator) {
        for (stepID, state) in workflowRunner.steps {
            guard let runID = state.runID else { continue }
            let islandID = "working-\(runID.uuidString.lowercased())"
            guard coordinator.document[islandID]?.kind == .island else { continue }
            let model = manager.lookups.runs.first { $0.id == runID }?.model
            guard let title = workflowRunner.stepTitle(stepID, model: model) else { continue }
            coordinator.setIslandTitle(islandID: islandID, title)
        }
    }

    // MARK: - The end island

    private func postWorkflowEnd(on coordinator: BoardCanvasCoordinator) {
        guard let outcome = workflowRunner.outcome, let plan = workflowRunner.plan,
              let workflowID = workflowRunner.workflowID else { return }
        let id = "workflow-end-\(workflowID.uuidString.lowercased())"
        guard coordinator.document[id] == nil else { return }
        let parent = workflowRunner.lastStepIslandID.flatMap { coordinator.document[$0]?.kind == .island ? $0 : nil }
        let text = workflowEndDocument(outcome: outcome, plan: plan)
        let title = plan.name.isEmpty ? "Workflow" : plan.name
        let result = coordinator.mintIsland(
            id: id, type: "openui", title: title,
            document: IslandDocument(text: text, revision: 0, status: .complete,
                                     source: .authored(jobID: workflowID, model: "workflow")),
            parentIslandID: parent, size: nil, cause: "workflow_end")
        guard case .applied = result else {
            AppModel.trace("workflow end island not placed result=\(result)")
            return
        }
        if let parent { coordinator.addConversationEdge(from: parent, to: id, label: Self.outcomeWord(outcome)) }
        AppModel.trace("workflow end island id=\(id) parent=\(parent ?? "none") outcome=\(outcome.trace)")
    }

    private func workflowEndDocument(outcome: WorkflowRunner.Outcome, plan: WorkflowPlan) -> String {
        var sentence = outcome.sentence(name: plan.name)
        if case let .stepFailed(_, reason) = outcome { sentence += " " + reason.prefix(1).uppercased() + reason.dropFirst() }
        let variant: String
        switch outcome {
        case .completed, .approved: variant = "success"
        case .capReached: variant = "warning"
        case .stopped: variant = "neutral"
        case .stepFailed: variant = "error"
        }
        var children = ["header", "outcome"]
        var body = [
            OpenUILang.statement("header", "CardHeader(\(OpenUILang.string(plan.name.isEmpty ? "Workflow" : plan.name)),"
                                 + " \(OpenUILang.string(Self.outcomeWord(outcome))))"),
            OpenUILang.statement("outcome", "Callout(\(OpenUILang.string(variant)), \(OpenUILang.string("Outcome")),"
                                 + " \(OpenUILang.string(sentence)))"),
        ]
        let outputs = workflowRunner.finalOutputs
        for (index, output) in outputs.enumerated() {
            let id = "output\(index + 1)"
            var detail = output.detail
            if detail.count > Self.maxEndOutput { detail = String(detail.prefix(Self.maxEndOutput)) + "\n\n…" }
            let heading = outputs.count > 1 ? "**\(output.stepName)**\n\n" : "**Final output · \(output.stepName)**\n\n"
            body.append(OpenUILang.statement(id, "TextContent(\(OpenUILang.string(heading + detail)))"))
            children.append(id)
        }
        var rows: [String] = []
        for (index, step) in plan.steps.enumerated() {
            let id = "step\(index + 1)"
            body.append(OpenUILang.statement(id, "ListItem(\(OpenUILang.string(step.name)),"
                                             + " \(OpenUILang.string(stepSummary(step))))"))
            rows.append(id)
        }
        body.append(OpenUILang.statement("steps", "ListBlock(\(OpenUILang.list(rows)))"))
        children.append("steps")
        return ([OpenUILang.statement("root", "Card(\(OpenUILang.list(children)))")] + body)
            .joined(separator: "\n")
    }

    private func stepSummary(_ step: WorkflowStep) -> String {
        guard let state = workflowRunner.steps[step.id], state.runs > 0 else { return "did not run" }
        var parts: [String] = []
        switch step.kind {
        case .person:
            parts.append("you")
        case let .agent(route):
            let used = state.runID.flatMap { runID in manager.lookups.runs.first { $0.id == runID }?.model }
            if let model = used ?? route.model?.id { parts.append(WorkflowRunner.shortModel(model)) }
        }
        parts.append("\(state.runs) round\(state.runs == 1 ? "" : "s")")
        switch state.status {
        case .failed: parts.append("failed")
        case .skipped: parts.append("skipped")
        case .running, .asking: parts.append("unfinished")
        case .waiting, .done: break
        }
        if let verdict = state.verdict { parts.append(state.note == nil ? verdict.rawValue : "\(verdict.rawValue), no verdict found") }
        return parts.joined(separator: " · ")
    }

    private static let maxEndOutput = 12_000

    private static func outcomeWord(_ outcome: WorkflowRunner.Outcome) -> String {
        switch outcome {
        case .completed: "Completed"
        case let .approved(round): "Approved at round \(round)"
        case let .capReached(round): "Cap reached at round \(round)"
        case .stopped: "Stopped"
        case let .stepFailed(step, _): "Step \(step) failed"
        }
    }

    // MARK: - Boxes and labels

    static func boxLabel(_ step: WorkflowStep) -> String {
        switch step.kind {
        case .person:
            return "\(step.name) · you"
        case let .agent(route):
            let model = route.model?.tier.displayName ?? step.unknownModel
                ?? route.harness.map { HarnessRegistry.current.displayName(for: $0) } ?? "Bicycle picks"
            return "\(step.name) · \(model)"
        }
    }

    static func arrowLabel(_ edge: WorkflowEdge) -> String? {
        switch edge.kind {
        case .next: return nil
        case .when: return "if \(edge.verdict == .revise ? "revise" : "approved")"
        case .loop:
            let verdict = edge.verdict == .approve ? "approved" : "revise"
            guard let cap = edge.cap, cap >= 1 else { return "if \(verdict) · needs a cap" }
            return "if \(verdict), at most \(cap) round\(cap == 1 ? "" : "s")"
        }
    }

    /// Only boxes on the board's document: hand-drawn rectangles and ellipses are, diamonds are not.
    private static func personBoxes(for plan: WorkflowPlan, in coordinator: BoardCanvasCoordinator) -> [String: String] {
        let drawn = coordinator.workflowDrawingBoxes
        var used = Set<String>()
        var out: [String: String] = [:]
        func usable(_ id: String) -> Bool {
            guard let object = coordinator.document[id], object.kind == .node || object.kind == .note else { return false }
            return !used.contains(id)
        }
        for step in plan.steps {
            if let box = drawn[step.id], usable(box.objectID) {
                out[step.id] = box.objectID
                used.insert(box.objectID)
                continue
            }
            let name = step.name.lowercased()
            let match = drawn.sorted { $0.key < $1.key }.first { _, box in
                guard let label = box.label?.lowercased(), usable(box.objectID) else { return false }
                return label == name || label.hasPrefix(name + " ") || label.contains(name)
            }
            if let match {
                out[step.id] = match.value.objectID
                used.insert(match.value.objectID)
            }
        }
        return out
    }

    private func restyle(_ looks: [String: BoxLook], focus: [String], on coordinator: BoardCanvasCoordinator) {
        var writes: [CanvasWrite] = []
        for (id, look) in looks.sorted(by: { $0.key < $1.key }) {
            guard let object = coordinator.document[id],
                  object.style.stroke != look.stroke || object.style.fill != look.fill else { continue }
            var next = object
            next.style.stroke = look.stroke
            next.style.fill = look.fill
            writes.append(CanvasWrite(op: .update(next), baseRevision: object.revision, author: .model))
        }
        guard !writes.isEmpty else { return }
        if case .stale = coordinator.applyModelWriteBatch(writes, focus: focus) {
            AppModel.trace("workflow board: restyle stale, left for the next change")
        }
    }
}

struct BoxLook: Equatable {
    var stroke: String?
    var fill: String?

    static let planned = BoxLook(stroke: "model", fill: nil)

    init(stroke: String?, fill: String?) {
        self.stroke = stroke
        self.fill = fill
    }

    init(_ status: WorkflowRunner.StepState.Status) {
        switch status {
        case .waiting: self = .planned
        case .running, .asking: self.init(stroke: WalkStyle.current.stroke, fill: WalkStyle.current.fill)
        case .done: self.init(stroke: WalkStyle.visited.stroke, fill: WalkStyle.visited.fill)
        case .failed: self.init(stroke: "bad", fill: nil)
        case .skipped: self.init(stroke: WalkStyle.queued.stroke, fill: nil)
        }
    }
}
