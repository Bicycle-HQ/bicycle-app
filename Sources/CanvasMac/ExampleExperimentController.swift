import Foundation
import CoreGraphics
import Base
import Compose
import Stage
import Whiteboard
import CanvasAssembly

/// The namespace and selected board bind every message to its owning example.
@MainActor
final class ExampleExperimentController {
    private let registry: CanvasCoordinatorRegistry
    private let adopter: WalkScriptAdopter
    private let scripts: WalkScriptStore
    private let selectedBoard: () -> UUID?
    private var keys: [UUID: String] = [:]
    private var configs: [UUID: String] = [:]
    private var generations: [UUID: Int] = [:]
    private var jobs: [UUID: Task<Void, Never>] = [:]
    /// Each drawing walks under its own root, so the controls act on it.
    private var roots: [UUID: Address] = [:]

    init(registry: CanvasCoordinatorRegistry, adopter: WalkScriptAdopter, scripts: WalkScriptStore,
         selectedBoard: @escaping () -> UUID?) {
        self.registry = registry; self.adopter = adopter; self.scripts = scripts; self.selectedBoard = selectedBoard
    }

    func install(_ script: WalkScript, boardID: UUID) {
        guard let coordinator = registry.coordinator(for: boardID) else { return }
        roots[boardID] = script.walk.root
        guard let form = script.record?.primitives, let experiment = form.experiment,
              let key = script.exampleNamespace else {
            jobs[boardID]?.cancel()
            generations[boardID, default: 0] += 1
            keys[boardID] = nil
            configs[boardID] = nil
            coordinator.onExampleExperiment = nil
            coordinator.setExampleExperiment(nil)
            return
        }
        // Replaying or answering on the same picture preserves its chosen inputs.
        if keys[boardID] == key, let config = configs[boardID] {
            coordinator.setExampleExperiment(config)
            return
        }
        jobs[boardID]?.cancel()
        generations[boardID, default: 0] += 1
        keys[boardID] = key
        var config = experiment.jsonObject
        config["key"] = key
        config["values"] = experiment.defaultValues
        config["form"] = form.jsonObject
        guard let data = try? JSONSerialization.data(withJSONObject: config),
              let json = String(data: data, encoding: .utf8) else { return }
        coordinator.onExampleExperiment = { [weak self] type, raw in self?.receive(type, raw, boardID: boardID) }
        configs[boardID] = json
        coordinator.setExampleExperiment(json)
        Trace.line("example experiment installed board=\(boardID.uuidString.prefix(8)) key=\(key) inputs=\(experiment.inputs.count)")
    }

    private func receive(_ type: String, _ raw: Data, boardID: UUID) {
        guard selectedBoard() == boardID,
              let payload = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let key = payload["key"] as? String, keys[boardID] == key else { return }
        if type == "exampleExperimentAction", let action = payload["action"] as? String {
            jobs[boardID]?.cancel()
            let root = roots[boardID] ?? Address(surface: "island-main")
            jobs[boardID] = Task { [adopter] in
                await adopter.experimentAction(action, root: root, boardID: boardID)
            }
            return
        }
        guard type == "exampleExperiment", let object = payload["form"] as? [String: Any],
              let form = ExampleForm.parse(object), let compilation = ExampleExperimentCompilation(form: form, namespace: key)
        else { return }
        if let previous = configs[boardID]?.data(using: .utf8),
           var config = try? JSONSerialization.jsonObject(with: previous) as? [String: Any] {
            config["values"] = payload["values"]
            if let data = try? JSONSerialization.data(withJSONObject: config),
               let json = String(data: data, encoding: .utf8) {
                configs[boardID] = json
            }
        }
        generations[boardID, default: 0] += 1
        let generation = generations[boardID]!
        jobs[boardID]?.cancel()
        jobs[boardID] = Task { [weak self] in
            guard let self else { return }
            await adopter.stopExperiment(boardID: boardID)
            guard !Task.isCancelled, generations[boardID] == generation, keys[boardID] == key,
                  selectedBoard() == boardID, let coordinator = registry.coordinator(for: boardID) else { return }
            let old = coordinator.document.objects.values.filter { $0.id.hasPrefix(key) || $0.id.hasPrefix("edge:" + key) }
            // Plan only this example, then preserve its old anchor when merging.
            let plan = DrawPlanner.plan(compilation.operations, in: CanvasDocument(), layout: LayeredLayout())
            var fresh = CanvasDocument()
            guard case .applied = fresh.applyBatch(plan.writes), !fresh.objects.isEmpty else { return }
            let oldBounds = old.filter { $0.kind != .edge && !$0.frame.isEmpty }.reduce(BoardRect.null) { $0.union($1.frame) }
            let newBounds = fresh.objects.values.filter { $0.kind != .edge && !$0.frame.isEmpty }.reduce(BoardRect.null) { $0.union($1.frame) }
            let dx = oldBounds.isNull ? 0 : oldBounds.minX - newBounds.minX
            let dy = oldBounds.isNull ? 0 : oldBounds.minY - newBounds.minY
            var writes = old.filter { fresh[$0.id] == nil }.map {
                CanvasWrite(op: .delete(id: $0.id), baseRevision: $0.revision, author: .model)
            }
            for var object in fresh.objects.values.sorted(by: { $0.id < $1.id }) {
                if object.kind != .edge { object.frame = object.frame.offsetBy(dx: dx, dy: dy) }
                let existing = coordinator.document[object.id]
                writes.append(CanvasWrite(op: existing == nil ? .create(object) : .update(object),
                                          baseRevision: existing?.revision, author: .model,
                                          journalAuthor: CollaborationRunner.journalAuthor))
            }
            guard case .applied = coordinator.applyModelWriteBatch(writes, focus: []) else { return }
            var next = compilation.script(drawingID: "island-main", document: coordinator.document)
            next.root = roots[boardID]
            scripts.remember(next, for: boardID.uuidString + "#island-main")
            if let subject = PresentationSkillRegistry.shared.packWalk(board: boardID) {
                PresentationSkillRegistry.shared.notePackExample(compilation.record, requested: subject,
                                                                 board: boardID, surface: "island-main")
            }
            Trace.line("example experiment recomputed board=\(boardID.uuidString.prefix(8)) key=\(key) steps=\(next.steps.count) model_calls=0")
            await adopter.adoptExperiment(next, boardID: boardID)
            if !Task.isCancelled, generations[boardID] == generation {
                coordinator.setExampleExperiment(configs[boardID])
            }
        }
    }
}
