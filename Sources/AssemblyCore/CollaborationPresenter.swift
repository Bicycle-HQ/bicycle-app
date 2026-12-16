import Base
import RuntimeCore
import KnowledgeBase
import Whiteboard
import Compose
import Stage
import Foundation

/// Draws the collaboration model's valid edits with the author "collaboration".
public struct CollaborationPresenter: PresentationBuilding {
    public let registry: CanvasCoordinatorRegistry
    public let boardID: @MainActor @Sendable () -> UUID?
    /// Says who wrote each object.
    public let journalEvents: @Sendable (UUID) -> [JournalEvent]
    public let model: any CollaborationModel
    /// `nil` builds the record from the document and journal alone.
    public var context: (@Sendable (UUID) async -> BoardContext?)?
    /// Used when nothing could be drawn.
    public var speak: @Sendable (String) -> Void = { _ in }
    /// The default asks for no steps.
    public var process: @Sendable (PresentationRequest) -> (stepwise: Bool, requestedSteps: Int?, startOver: Bool) = { _ in
        (false, nil, false)
    }
    /// `startOver` applies the reset before step 1.
    public var onScript: @Sendable (UUID, WalkScript, _ startOver: Bool) async -> Void = { _, _, _ in }
    /// A walk writer of a turn that lost the picture draws, says and adopts nothing.
    public var owns: @Sendable (_ boardID: UUID, _ operation: UUID?) -> Bool = { _, _ in true }
    /// A start over replays it with no model call. Shared by every copy of the presenter.
    public var scripts = WalkScriptStore()
    /// The worked example's truth check, on the strongest route the board has.
    public var exampleWriter: ExampleWriterModel?

    /// The Mac's asks the `entire graph` CLI on an expand; the web's also tells the host each batch.
    public typealias MakeDrawer = @Sendable (_ registry: CanvasCoordinatorRegistry, _ boardID: UUID,
                                             _ layout: (any LayoutEngine)?) -> any CanvasDrawing
    public var makeDrawer: MakeDrawer

    /// An expand draws nothing inside.
    public static let plainDrawer: MakeDrawer = { registry, boardID, layout in
        CanvasDrawer(registry: registry, boardID: boardID, layout: layout ?? LayeredLayout(), graph: NoCodeGraph(),
                     journalAuthor: CollaborationRunner.journalAuthor)
    }

    public init(registry: CanvasCoordinatorRegistry, boardID: @escaping @MainActor @Sendable () -> UUID?,
                journalEvents: @escaping @Sendable (UUID) -> [JournalEvent], model: any CollaborationModel,
                context: (@Sendable (UUID) async -> BoardContext?)? = nil,
                speak: @escaping @Sendable (String) -> Void = { _ in },
                process: @escaping @Sendable (PresentationRequest)
                    -> (stepwise: Bool, requestedSteps: Int?, startOver: Bool) = { _ in (false, nil, false) },
                onScript: @escaping @Sendable (UUID, WalkScript, _ startOver: Bool) async -> Void = { _, _, _ in },
                owns: @escaping @Sendable (_ boardID: UUID, _ operation: UUID?) -> Bool = { _, _ in true },
                scripts: WalkScriptStore = WalkScriptStore(), exampleWriter: ExampleWriterModel? = nil,
                makeDrawer: @escaping MakeDrawer = CollaborationPresenter.plainDrawer) {
        self.registry = registry
        self.boardID = boardID
        self.journalEvents = journalEvents
        self.model = model
        self.context = context
        self.speak = speak
        self.process = process
        self.onScript = onScript
        self.owns = owns
        self.scripts = scripts
        self.exampleWriter = exampleWriter
        self.makeDrawer = makeDrawer
    }

    public func present(_ request: PresentationRequest) async {
        _ = await draw(request)
    }

    /// When the plan does not set it, a process staged this turn (stepwise, not a replay) is new; everything else edits.
    public static func drawing(for request: PresentationRequest, stepwise: Bool, startOver: Bool,
                        objects: [CanvasObject] = []) -> CollaborationInput.Drawing {
        switch request.drawing {
        case .new: return .new
        case let .edit(address): return .edit(address)
        case let .walk(address):
            // The drawing that holds the address's element, boxes in arrow order.
            let drawing = address.part.flatMap { WhiteboardDrawings.drawing(containing: $0, in: objects) }
            guard let drawing else { return .edit(address) }
            return .walk(address, order: drawing.boxes)
        case nil: return stepwise && !startOver ? .new : .edit(nil)
        }
    }

    /// `nil` when nothing was drawn.
    public func draw(_ request: PresentationRequest) async -> UUID? {
        if case let .drawn(id) = await drawResult(request) { return id }
        return nil
    }

    public func drawResult(_ request: PresentationRequest) async -> WhiteboardDrawResult {
        guard request.place != .island else { return .nothingDrawn }
        guard let (id, input, process) = await collaborationInput(request, process: { self.process(request) }) else {
            Trace.line("collaboration: no whiteboard open; nothing drawn")
            return .nothingDrawn
        }
        let registry = self.registry
        let drawing = input.drawing
        // A new picture turn returns to the single whiteboard.
        if drawing.isNew {
            await MainActor.run { registry.coordinator(for: id)?.endSplit("new picture turn") }
        }
        // Once a newer turn takes the picture, this writer's late outputs are dropped.
        let operation = request.operationID
        let owns = self.owns
        // A new stepwise drawing never walks under the shared root, so it cannot replace another drawing's walk.
        let walkRoot: Address?
        if let root = request.walkRoot, let part = root.part {
            walkRoot = Address(surface: input.drawingID, part: part)
        } else if process.stepwise, !process.startOver {
            walkRoot = Address(surface: input.drawingID, part: "p-" + String(UUID().uuidString.prefix(8)).lowercased())
        } else {
            walkRoot = nil
        }
        let latch = StaleWriterLatch(
            stepwise: process.stepwise, owns: { owns(id, operation) },
            turn: operation.map { String($0.uuidString.prefix(8)).lowercased() } ?? "none",
            walk: walkRoot?.traceName ?? Address(surface: input.drawingID).traceName)
        let drawer = TurnOwnedDrawer(
            base: makeDrawer(registry, id, drawing.isNew ? NewAreaLayout() : LayeredLayout()),
            owned: { latch.owned("draw") })
        let live: @Sendable () async -> CanvasDocument? = {
            await MainActor.run { registry.coordinator(for: id)?.document }
        }
        let speak = self.speak
        let ownedSpeak: @Sendable (String) -> Void = { line in
            guard latch.owned("speech") else { return }
            speak(line)
        }
        let (outcome, written) = await CollaborationRunner(model: model, drawer: drawer, speak: ownedSpeak,
                                                           liveDocument: live, scripts: scripts,
                                                           exampleWriter: exampleWriter,
                                                           owns: { latch.owned("record") })
            .runWithScript(input)
        var script = written
        if let walkRoot { script?.root = walkRoot }
        script?.operation = operation
        if let script, !script.steps.isEmpty {
            if latch.owned("script") {
                await onScript(id, script, process.startOver)
            } else {
                return .skipped(reason: "stale turn")
            }
        }
        if !latch.owned("result") { return .skipped(reason: "stale turn") }
        if case let .skipped(reason) = outcome { return .skipped(reason: reason) }
        if case .nothingToChange(attempts: 0) = outcome { return .drawn(boardID: id) }
        // Steps over a drawing already there: the board shows something.
        if case .nothingToChange = outcome, let script, !script.steps.isEmpty { return .drawn(boardID: id) }
        if case let .drawn(drawn, _) = outcome, drawn.wrote { return .drawn(boardID: id) }
        return .nothingDrawn
    }

    /// The same call 1 a whiteboard walk makes, over the same board record.
    public func example(_ request: PresentationRequest) async -> WalkExample? {
        // Not `process(request)`: that takes the staged process, which belongs to a drawing.
        guard let explanation = request.explanation,
              let (id, input, _) = await collaborationInput(request, process: { (false, nil, false) }) else {
            return nil
        }
        let registry = self.registry
        let drawer = makeDrawer(registry, id, nil)
        return await CollaborationRunner(model: model, drawer: drawer, speak: speak,
                                         liveDocument: { nil }, scripts: scripts, exampleWriter: exampleWriter)
            .exampleJSON(input, explanation)
    }

    /// Started by `ReplyProcessor` right after the decision; `drawResult` and `example` read this task.
    public func writeExample(_ request: PresentationRequest) async -> ExampleOutcome {
        guard let explanation = request.explanation else { return .failed("no explanation way") }
        // `process(request)` consumes the staged walk; `drawResult` must stay its sole consumer.
        guard let (id, input, _) = await collaborationInput(request, process: { (false, nil, false) }) else {
            return .failed("no board open")
        }
        let drawer = makeDrawer(registry, id, nil)
        return await CollaborationRunner(model: model, drawer: drawer, speak: speak,
                                         liveDocument: { nil }, scripts: scripts, exampleWriter: exampleWriter)
            .primitivesOutcome(input, explanation)
    }

    private func collaborationInput(_ request: PresentationRequest,
                                    process staged: () -> (stepwise: Bool, requestedSteps: Int?, startOver: Bool)) async
        -> (UUID, CollaborationInput, (stepwise: Bool, requestedSteps: Int?, startOver: Bool))? {
        let registry = self.registry
        let boardID = self.boardID
        guard let snapshot = await MainActor.run(body: { () -> (UUID, [CanvasObject], [String])? in
            guard let id = boardID(), let coordinator = registry.coordinator(for: id) else { return nil }
            return (id, Array(coordinator.document.objects.values), coordinator.selectedSketchIDs)
        }) else { return nil }
        let (id, objects, selection) = snapshot
        let request = Self.withPackWalkRules(request, boardID: id)
        let record: BoardContext
        if let context, let built = await context(id) {
            record = built
        } else {
            let provenance = BoardContextBuilder.provenance(fromJournal: journalEvents(id))
            record = BoardContextBuilder(sources: .init(objects: { objects }, provenance: { provenance })).build()
        }
        let process = staged()
        let drawing = Self.drawing(for: request, stepwise: process.stepwise, startOver: process.startOver,
                                   objects: objects)
        if let order = drawing.walkOrder {
            Trace.line("collaboration: walking the drawing already there boxes=\(order.count) "
                       + "order=\(order.joined(separator: ","))")
        }
        let sketchID = objects.first { $0.kind == .island
            && $0.island?.islandType == NativeIslandCatalog.excalidraw.type }?.id
            ?? NativeIslandCatalog.excalidraw.objectID
        let input = CollaborationInput(
            request: request,
            view: BoardContextViews.collaborationView(record),
            selection: selection,
            decisionIDs: CollaborationBoard.decisionIDs(in: objects),
            containerIDs: CollaborationBoard.containerIDs(in: objects),
            walk: WhiteboardWalk(objects: objects),
            stepwise: process.stepwise,
            requestedSteps: process.requestedSteps,
            drawingID: sketchID,
            startOver: process.startOver,
            scriptKey: "\(id.uuidString)#\(sketchID)",
            drawing: drawing,
            tokenIDs: CollaborationBoard.tokenIDs(in: objects))
        return (id, input, process)
    }
}

extension CollaborationPresenter {
    /// A `walk_place: whiteboard` pack's walk uses its `whiteboard_walk` rules and the held source.
    public static func withPackWalkRules(_ request: PresentationRequest, boardID: UUID) -> PresentationRequest {
        guard request.place != .island, let example = request.teachingExample,
              let skill = PresentationSkillRegistry.shared.skill(example.skill),
              skill.presentation.walksOnWhiteboard(),
              let rules = skill.presentation.prompt("whiteboard_walk") else { return request }
        var changed = request
        var blocks = [request.voiceContext.trimmingCharacters(in: .whitespacesAndNewlines),
                      "WALK RULES (presentation skill \(skill.tag)):\n" + rules]
        var material = "none"
        if let record = SourceRecordStore.shared.record(board: boardID), !record.isCode {
            // Only the matching parts on the walk budget; one oversized part is given as its best passages.
            let budget = SourceMaterialPolicy.budget(.walk)
            var held = record.material(for: request.question, lane: .walk)
            if held.units.isEmpty, !held.complete {
                let passages = record.passagesBlock(record.hits(request.question, limit: 6), cap: budget)
                held = SourceMaterial(text: passages, complete: false, units: [], leftOut: held.leftOut,
                                      budget: budget)
            }
            blocks.append(held.text)
            material = held.traceLine + " kept=" + (held.units.isEmpty ? "passages" : held.units.joined(separator: ","))
        }
        changed.voiceContext = blocks.filter { !$0.isEmpty }.joined(separator: "\n\n")
        Trace.line("collaboration: pack walk rules skill=\(skill.tag) material=\(material)")
        return changed
    }
}

extension CollaborationPresenter: WhiteboardDrawing {}

/// A write from a turn that lost the picture is dropped.
struct TurnOwnedDrawer: CanvasDrawing {
    let base: any CanvasDrawing
    let owned: @Sendable () -> Bool

    func draw(_ operations: [DrawOperation], cancellation: CancelToken?) async -> DrawOutcome {
        guard owned() else { return DrawOutcome(sentence: "", wrote: false) }
        return await base.draw(operations, cancellation: cancellation)
    }

    func draw(_ operations: [DrawOperation], allowingClear: Bool,
              cancellation: CancelToken?) async -> DrawOutcome {
        guard owned() else { return DrawOutcome(sentence: "", wrote: false) }
        return await base.draw(operations, allowingClear: allowingClear, cancellation: cancellation)
    }
}

/// By turn identity, not timing: once a newer turn took the picture, the writer is stale for good.
final class StaleWriterLatch: @unchecked Sendable {
    private let lock = Lock()
    private var stale = false
    private let stepwise: Bool
    private let owns: @Sendable () -> Bool
    private let turn: String
    private let walk: String

    init(stepwise: Bool, owns: @escaping @Sendable () -> Bool, turn: String, walk: String) {
        self.stepwise = stepwise
        self.owns = owns
        self.turn = turn
        self.walk = walk
    }

    func owned(_ part: String) -> Bool {
        guard stepwise else { return true }
        // nil: still owned; true: dropped now for the first time.
        let droppedNow: Bool? = lock.withLock {
            if stale { return false }
            if owns() { return nil }
            stale = true
            return true
        }
        guard let droppedNow else { return true }
        if droppedNow {
            Trace.line("walk stale-writer dropped turn=\(turn) walk=\(walk) part=\(part)"
                       + " reason=a newer turn took the picture")
        }
        return false
    }
}
