import Foundation
import Base
import KnowledgeBase
import Whiteboard
import VoiceTurn

public enum ImageCoordinatorError: Error, Equatable, Sendable {
    case emptyData
    case identifierCollision
}

/// Owns a board canvas's loop: replays the journal into `document`, lifts island changes into
/// journaled writes, narrates user edits, and pushes the document to every page that posts `ready`.
@MainActor
public final class BoardCanvasCoordinator {

    public let boardID: UUID

    /// Removing an island also removes its working-memory entry. Nil writes nothing.
    public var workingMemory: (any WorkingMemoryCacheWriting)?
    public let sessionID: String

    /// All mutation goes through `applyJournaled` so no write lands without its journal event.
    public private(set) var document = CanvasDocument()

    /// One-directional mirror: views never write `islands` back; they gesture through `frameController`.
    public let canvas = BaseCanvasModel()

    /// Implicitly unwrapped because its closure needs `self`; assigned once in `init`.
    public private(set) var hosts: IslandHostRegistry!

    public var islandHost: IslandHostModel { host(for: sketchIslandID) }

    private var exampleExperimentJSON: String?
    public var onExampleExperiment: ((String, Data) -> Void)?
    public func setExampleExperiment(_ json: String?) {
        exampleExperimentJSON = json
        islandHost.send(.setExampleExperiment(configJSON: json))
    }

    public var sketchIslandID: String {
        island(ofType: NativeIslandCatalog.excalidraw.type)?.id
            ?? NativeIslandCatalog.excalidraw.objectID
    }

    public private(set) var frameController: IslandFrameController!
    private var minimizedBeforePresentation: String?

    /// A minimized island is restored before its contents are presented.
    @discardableResult
    public func presentIsland(_ id: String) -> Bool {
        guard let object = document[id], object.kind == .island else { return false }
        if canvas.presentedIslandID == id { return true }
        if canvas.presentedIslandID != nil { canvas.endPresentation("another island presented") }
        guard canvas.present(id) else { return false }
        if object.island?.minimized == true {
            minimizedBeforePresentation = id
            frameController.toggleMinimized(id: id)
        }
        return true
    }

    /// Whiteboard (or island `main`) and companion side by side, about 58/42, stacked in a narrow window.
    @discardableResult
    public func presentSplit(main: String, companion: String) -> Bool {
        guard document[main]?.kind == .island, document[companion]?.kind == .island else {
            Trace.line("split view refused main=\(main) companion=\(companion) reason=not islands")
            return false
        }
        if document[companion]?.island?.minimized == true { frameController.toggleMinimized(id: companion) }
        // Uses the layout with the larger drawing scale; below `splitScaleFloor` the companion is
        // shown alone.
        func drawingScale(_ rects: (main: BoardRect, side: BoardRect)) -> Double {
            guard main == sketchIslandID else { return 0 }
            let frames = document.objects.values.filter { $0.kind != .island && !$0.hidden }.map(\.frame)
                .filter { !$0.isNull && !$0.isInfinite && ($0.width > 0 || $0.height > 0) }
            guard let first = frames.first else { return 0 }
            let bounds = frames.dropFirst().reduce(first) { $0.union($1) }
            let page = BoardSize(width: rects.main.width, height: max(1, rects.main.height - Self.islandChromeHeight))
            return Self.pageFitFactor * min(page.width / max(1, bounds.width), page.height / max(1, bounds.height))
        }
        let side = BaseCanvasModel.presentationRects(in: canvas.viewportSize, split: true, stacked: false)
        let stack = BaseCanvasModel.presentationRects(in: canvas.viewportSize, split: true, stacked: true)
        let sideScale = drawingScale(side)
        let stackScale = drawingScale(stack)
        let stacked = main == sketchIslandID && stackScale > sideScale
        if main == sketchIslandID, max(sideScale, stackScale) > 0, max(sideScale, stackScale) < Self.splitScaleFloor {
            Trace.line("split view refused main=\(main) companion=\(companion) reason=drawing_scale "
                       + "side=\(String(format: "%.2f", Double(sideScale))) stacked=\(String(format: "%.2f", Double(stackScale))) "
                       + "floor=\(Self.splitScaleFloor); the companion is shown alone")
            canvas.splitStacked = false
            return presentIsland(companion)
        }
        canvas.splitStacked = stacked
        guard canvas.presentSplit(main: main, companion: companion) else {
            Trace.line("split view refused main=\(main) companion=\(companion) reason=no viewport")
            return false
        }
        let rects = stacked ? stack : side
        let scale = stacked ? stackScale : sideScale
        if main == sketchIslandID, walkCameraIDs != nil {
            islandHost.send(.walkCamera(hold: true, blockIDs: Array(walkCameraIDs ?? [])))
        }
        Trace.line("split view on main=\(main) companion=\(companion)"
                   + " main=\(Int(rects.main.width))x\(Int(rects.main.height))"
                   + " side=\(Int(rects.side.width))x\(Int(rects.side.height))"
                   + " drawing_scale=\(String(format: "%.2f", Double(scale)))"
                   + " layout=\(stacked ? "stacked" : "side")"
                   + " companion_min_font_px=\(Int((Self.islandMinFontPx * canvas.viewport.zoom).rounded()))")
        return true
    }

    static let islandMinFontPx: Double = 13

    /// Evidence: loop runs r23 (BFS 0.65, radix 0.30).
    static let splitScaleFloor: Double = 0.7

    public func endSplit(_ cause: String) {
        canvas.endSplit(cause)
    }

    public func toggleIslandPresentation(_ id: String) {
        if canvas.presentedIslandID == id { canvas.endPresentation("presentation toggled") }
        else { _ = presentIsland(id) }
    }

    public private(set) var replaySkipped = 0

    public private(set) var decorationsSkipped = 0

    // MARK: - Conversation

    public var onIslandAction: ((String, IslandAction) -> Void)?

    public var onRenderErrors: ((String, [String]) -> Void)?

    public var onIslandFittedToContent: ((String) -> Void)?

    public var onPreviewRemoved: (@MainActor (_ islandID: String, _ taskID: String?) -> Void)?

    // MARK: - Selection

    public private(set) var selectedAnchor: IslandDocument.Anchor?

    public private(set) var selectedText: String?

    /// Falls back to the anchored block's own statements, so the model never gets a question with
    /// no antecedent.
    public var selectedTextForTurn: String? {
        if let selectedText, !selectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return selectedText
        }
        guard let anchor = selectedAnchor, let block = anchor.block,
              let text = document[anchor.islandID]?.island?.document?.text else { return nil }
        return FollowUpRouter.blockText(for: block, in: text)
    }

    /// Unknown ids are kept (the page is the authority); `selectedSketchNodes` drops them.
    public private(set) var selectedSketchIDs: [String] = []

    /// Hand-drawn shapes have no stamps, so this can be non-empty while `selectedSketchIDs` is empty.
    public private(set) var selectedSketchElementIDs: [String] = []

    public var whiteboardHasSelection: Bool {
        !selectedSketchIDs.isEmpty || !selectedSketchElementIDs.isEmpty
    }

    public var onSelectionChanged: (() -> Void)?

    public let laser: LaserSession

    /// Known nodes only, deduplicated: an edge id means nothing to the model, and a node and its
    /// bound label post the same id.
    public var selectedSketchNodes: [CanvasObject] {
        var seen = Set<String>()
        return selectedSketchIDs.compactMap { id in
            guard seen.insert(id).inserted,
                  let object = document[id], object.kind == .node else { return nil }
            return object
        }
    }

    public func workflowDrawing() -> String? {
        let selected = selectedSketchIDs + selectedSketchElementIDs
        guard !selected.isEmpty else {
            workflowDrawingBoxes = [:]
            return nil
        }
        workflowDrawingBoxes = Dictionary(
            WorkflowDrawing.boxes(elements: sketchElements, selected: selected)
                .map { ($0.key, (objectID: $0.objectID, label: $0.label)) },
            uniquingKeysWith: { first, _ in first })
        return WorkflowDrawing.describe(elements: sketchElements, selected: selected)
    }

    /// Keyed by the compiler's box key ("n1"): the board object (`ElementMapping.mintedID` if unstamped) and label.
    public private(set) var workflowDrawingBoxes: [String: (objectID: String, label: String?)] = [:]
    /// Titles that win over any title an `updateDocument` is given, by island id.
    var pinnedIslandTitles: [String: String] = [:]

    public var sketchSelectionForPrompt: [SketchSelection] {
        selectedSketchNodes.map { SketchSelection(id: $0.id, label: $0.label ?? $0.id) }
    }

    // MARK: Task areas (`BoardCanvasCoordinator+TaskAreas.swift`)

    /// Each open task owns an area on the board and its islands are placed in it.
    public var boardTasks: BoardTaskStore? {
        didSet { installTaskAreas() }
    }
    public var taskRunState: (@MainActor (BoardTask) -> TaskRunState)?
    /// Lets an island linked to a task right after minting move into the task's area before anyone moves it.
    var recentMints: [String: (frame: BoardRect, at: Date)] = [:]
    var lastTaskStatus: [UUID: BoardTask.AreaStatus] = [:]
    var refreshingTaskAreas = false
    var shownTaskAreas: Set<UUID> = []

    // MARK: Editable documents (`BoardCanvasCoordinator+Editable.swift`)

    var editableHistory: [SurfaceID: [DocumentVersion]] = [:]
    /// Not journaled: the brainstorm session owns approval.
    public var approvedDocuments: [SurfaceID: Int] = [:]
    var editsInFlight: [SurfaceID: [(id: String, section: String?)]] = [:]
    var editFailures: [SurfaceID: (text: String, until: Date)] = [:]
    public internal(set) var editableCaret: Address? {
        didSet { contextMirror.editingChanged(focus: writingFocus, caretSurface: editableCaret?.surface) }
    }
    public internal(set) var editableHighlight: (address: Address, text: String)?
    public internal(set) var writingFocus: SurfaceID? {
        didSet { contextMirror.editingChanged(focus: writingFocus, caretSurface: editableCaret?.surface) }
    }
    public var stripText: ((_ sectionName: String) -> String?)?
    public var onBriefRequested: ((String) -> (shown: SurfaceID?, line: String?))?
    public var onWorkflowCompiled: ((WorkflowDraft, Bool) -> String)?
    public var onWorkflowLine: ((String, Bool) -> Void)?
    public var onWorkflowTurn: ((Decide.WorkflowTurn) -> String?)?
    public var workflowFacts: (() -> (pending: Bool, question: String?, running: Bool))?
    public var savedWorkflowNames: (() -> [String])?
    public var workflowCompileID: UUID?
    public private(set) var sketchElements: [MappableElement] = []
    /// Laser targets trust the stored camera only when the last batch carried one.
    var sketchCameraReported = false
    var islandTitleBarHeights: [String: Double] = [:]
    public var onDocumentAction: ((SurfaceID, String) -> Void)?
    public var onChangeUndone: ((SurfaceID, Patch, Int) -> Void)?
    /// A saved image path never changes what it shows, so an entry never goes stale.
    var imagePreviews: [String: String] = [:]
    var imagePreviewsInFlight: Set<String> = []
    #if DEBUG
    var imageRootForTests: URL?
    var imageWorkForTests: [Task<Void, Never>] = []
    #endif

    /// Only the first push after `ready` may carry the stored viewport; any later push that moves
    /// it yanks the person's canvas.
    private var pushShouldRestoreViewport = false

    /// Shapes Canvas pushed in the last `canvasEchoWindow` seconds. A lifted object matching one is
    /// Canvas's late echo, never the person's edit.
    private var recentCanvasShapes: [String: [(at: Date, shape: CanvasShape)]] = [:]
    static let canvasEchoWindow: TimeInterval = 10
    static let canvasEchoDepth = 6

    struct CanvasShape: Equatable {
        var frame: BoardRect?
        var label: String?
        var from: String?
        var to: String?
        var edgeLabel: String?

        init(_ object: CanvasObject) {
            let isEdge = object.kind == .edge
            frame = isEdge ? nil : object.frame
            label = object.label.map { $0.filter { !$0.isWhitespace } }
            from = object.edge?.from
            to = object.edge?.to
            edgeLabel = object.edge?.edgeLabel.map { $0.filter { !$0.isWhitespace } }
        }
    }

    /// Only `.model` objects: a person's undo back to their own shape must not be dropped as an echo.
    private func recordCanvasShapes(_ objects: [CanvasObject], at now: Date = Date()) {
        for object in objects where object.author == .model {
            let shape = CanvasShape(object)
            var held = (recentCanvasShapes[object.id] ?? []).filter { now.timeIntervalSince($0.at) < Self.canvasEchoWindow }
            if held.last?.shape != shape { held.append((now, shape)) } else { held[held.count - 1].at = now }
            recentCanvasShapes[object.id] = Array(held.suffix(Self.canvasEchoDepth))
        }
    }

    private func isLateCanvasEcho(_ object: CanvasObject, existing: CanvasObject, now: Date = Date()) -> Bool {
        let shape = CanvasShape(object)
        guard shape != CanvasShape(existing), let held = recentCanvasShapes[object.id] else { return false }
        return held.contains { now.timeIntervalSince($0.at) < Self.canvasEchoWindow && $0.shape == shape }
    }

    private let appendEvent: (JournalEvent) -> Void
    private let coalescer: DeltaCoalescer

    /// A separate locked object because the sink runs inside the coalescer actor, not the main actor.
    private let narration = NarrationLedger()

    /// Lock-backed: user edits are recorded from the coalescer actor and read by the voice pipeline.
    public let contextMirror = BoardContextMirror()

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    /// `events`: oldest first, so this type never touches SQLite. `narrationSink` is `@Sendable`
    /// because the quiet-window flush fires off the main actor.
    public init(
        boardID: UUID,
        sessionID: String,
        events: [JournalEvent],
        appendEvent: @escaping (JournalEvent) -> Void,
        narrationSink: @escaping @Sendable (String) -> Void,
        sendToPage: @escaping IslandHostRegistry.SendToPage,
        clock: DeltaCoalescerClock = SystemClock(),
        laserCapturer: any CanvasCapturing = NoCanvasCapture()
    ) {
        self.boardID = boardID
        self.sessionID = sessionID
        self.appendEvent = appendEvent
        self.laser = LaserSession(capturer: laserCapturer)

        // Built before `self` exists so it cannot capture the coordinator.
        let narration = self.narration
        let mirror = self.contextMirror
        self.coalescer = DeltaCoalescer(clock: clock) { batch in
            let (pairs, labels) = narration.drain(for: batch)
            if let sentence = DeltaNarrator.narrateBatch(pairs, labelFor: { labels[$0] }) {
                narrationSink(sentence)
            }
            Self.recordUserChanges(pairs, labels: labels, into: mirror, at: Date())
        }

        // Closures that need `self` run on the main actor in practice; `assumeIsolated` states that contract.
        self.hosts = IslandHostRegistry(sendToPage: sendToPage)
        self.frameController = IslandFrameController(
            read: { [weak self] id in
                MainActor.assumeIsolated { self?.document[id] }
            },
            write: { [weak self] write in
                MainActor.assumeIsolated {
                    self?.applyGestureWrite(write) ?? .applied(newRevision: -1)
                }
            }
        )

        // Focus moving elsewhere means "this" no longer names the highlighted block.
        canvas.onFocusChange = { [weak self] focused in
            guard let self, let anchor = self.selectedAnchor, anchor.islandID != focused else { return }
            self.selectedAnchor = nil
            self.selectedText = nil
            self.notifySelectionChanged()
        }
        canvas.onShowPart = { [weak self] address, emphasis in
            self?.showPart(address, emphasis: emphasis)
        }
        canvas.onIslandInViewChange = { [mirror] id in mirror.islandInViewChanged(id) }
        mirror.islandInViewChanged(canvas.islandInViewID)
        canvas.onPresentationEnd = { [weak self] id in
            guard let self, self.minimizedBeforePresentation == id else { return }
            self.minimizedBeforePresentation = nil
            if self.document[id]?.island?.minimized == false {
                self.frameController.toggleMinimized(id: id)
            }
        }

        laser.resolver = { [weak self] stroke in self?.resolveLaser(stroke) }

        open(events: events)
    }

    // MARK: - Hosts

    /// The kind comes from the island object's `islandType`, never its id. Returns an existing host
    /// first: `mintIsland` must journal its create before asking for a host.
    public func host(for islandID: String) -> IslandHostModel {
        if let existing = hosts.existingHost(for: islandID) { return existing }

        let type = document[islandID]?.island?.islandType
        let descriptor = type.flatMap { NativeIslandCatalog.entry(for: $0).web }
        Trace.line(
            "island host created id=\(islandID) bundle=\(descriptor?.bundleName ?? "none")"
        )

        switch descriptor?.persistence ?? .document {
        case .scene:
            // Every page that says `ready` gets the whole document. Open does not push: the queue
            // would drain to the first page and leave a remount blank.
            return hosts.host(
                for: islandID,
                changeSink: { [weak self] batch in
                    guard let self else { return }
                    Task { @MainActor in
                        await self.handleIslandChange(
                            elements: batch.elements,
                            appStateVersion: batch.appStateVersion,
                            appState: batch.appState,
                            elementsJSON: batch.elementsJSON
                        )
                    }
                },
                onInbound: { [weak self] inbound in
                    switch inbound {
                    case let .sketchSelection(ids, elementIDs):
                        self?.setSketchSelection(ids, elementIDs: elementIDs)
                    case let .unknown(type, raw) where type == "exampleExperiment" || type == "exampleExperimentAction":
                        self?.onExampleExperiment?(type, raw)
                    default: break
                    }
                },
                onReady: { [weak self] in
                    self?.pushShouldRestoreViewport = true
                    self?.pushScene()
                    self?.pageReloadedCues()
                    if let self { self.islandHost.send(.setExampleExperiment(configJSON: self.exampleExperimentJSON)) }
                }
            )
        case .document:
            return hosts.host(
                for: islandID,
                changeSink: { _ in },
                onInbound: { [weak self] inbound in
                    self?.handleDocumentInbound(islandID: islandID, inbound)
                },
                onReady: { [weak self] in
                    Trace.line("island host ready id=\(islandID)")
                    if let self, self.document[islandID]?.island?.editable != nil {
                        Trace.line("document page loaded id=\(islandID)")
                        self.pushLoadDocument(islandID)
                        return
                    }
                    Trace.line("openui page loaded id=\(islandID)")
                    // A document island has no queued scene to fall back on, so ready pushes its content explicitly.
                    guard let self, let object = self.document[islandID],
                          let doc = object.island?.document else { return }
                    self.hosts.existingHost(for: islandID)?.send(
                        .setDocument(text: doc.renderedText(islandTitle: object.label),
                                     streaming: doc.status == .streaming)
                    )
                    self.hosts.existingHost(for: islandID)?.send(.setScenarioValues(states: doc.scenarios))
                }
            )
        }
    }

    func handleDocumentInbound(islandID: String, _ inbound: IslandInbound) {
        switch inbound {
        case .action(let actionType, let paramsJSON, let message):
            Trace.line(
                "island inbound id=\(islandID) action \(actionType) \(message.prefix(60))"
            )
            onIslandAction?(islandID, IslandAction(actionType: actionType, paramsJSON: paramsJSON, message: message))
        case .selection(let blockID, let text):
            setDocumentSelection(islandID: islandID, blockID: blockID, text: text)
        case .scenarioChanged(let statementID, let schemaKey, let values, let documentText):
            guard !statementID.isEmpty, statementID.utf8.count <= 1_024,
                  !schemaKey.isEmpty, schemaKey.utf8.count <= 65_536,
                  !values.isEmpty, values.count <= 64, values.keys.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 1_024 }), values.values.allSatisfy(\.isFinite),
                  documentText == document[islandID]?.island?.document?.text else { return }
            _ = updateScenario(islandID: islandID, statementID: statementID, schemaKey: schemaKey, values: values)
        case .sketchSelection(let ids, _):
            Trace.line("island inbound id=\(islandID) sketchSelection ignored \(ids.count)")
        case .documentError(let errors):
            // Only the page can see a figure that came out wrong; hand it to the owner and trace it.
            Trace.line(
                "island inbound id=\(islandID) documentError count=\(errors.count)"
                    + " \(errors.joined(separator: "; ").prefix(200))"
            )
            if Trace.isEnabled, let text = document[islandID]?.island?.document?.text {
                for line in Self.documentErrorStatements(errors: errors, document: text) {
                    Trace.line("island documentError id=\(islandID) \(line)")
                }
            }
            onRenderErrors?(islandID, errors)
        case .contentSize(let width, let height, let contentHeight, let figureWidth):
            fitIslandToContent(islandID, page: BoardSize(width: width, height: height),
                               contentHeight: contentHeight, figureWidth: figureWidth)
        case .debug(let text):
            Trace.line("island inbound id=\(islandID) debug \(text.prefix(2_000))")
        case .docSaved, .docCaret, .docUndoBlock, .docAction, .docEscape, .docTyping, .docImage:
            handleEditableInbound(islandID: islandID, inbound)
        case .change, .snapshot, .unknown:
            let name: String
            switch inbound {
            case .docSaved, .docCaret, .docUndoBlock, .docAction, .docEscape, .docTyping, .docImage:
                name = "doc" // unreachable — handled above
            case .change: name = "change"
            case .snapshot: name = "snapshot"
            case .debug: name = "debug"
            case .documentError: name = "documentError"
            case .unknown(let type, _): name = "unknown(\(type))"
            case .action: name = "action"
            case .selection, .sketchSelection: name = "selection"
            case .scenarioChanged: name = "scenarioChanged"
            case .contentSize: name = "contentSize"
            }
            Trace.line("island inbound id=\(islandID) \(name)")
        }
    }

    /// Trace-only: the statement each render error is about, plus lines mentioning X for "no node named X".
    nonisolated static func documentErrorStatements(errors: [String], document: String) -> [String] {
        let lines = document.components(separatedBy: "\n")
        var out: [String] = []
        for error in errors {
            if let colon = error.firstIndex(of: ":") {
                let id = error[..<colon].trimmingCharacters(in: .whitespaces)
                if let line = lines.first(where: { OpenUILang.statementID(of: $0) == id }) {
                    out.append("statement=\(id) text=\(line.prefix(600))")
                }
            }
            guard let range = error.range(of: "no node named ") else { continue }
            let name = error[range.upperBound...].prefix { !$0.isWhitespace && $0 != ";" && $0 != "," }
            guard !name.isEmpty else { continue }
            let naming = lines.filter { $0.contains(name) }
            if naming.isEmpty {
                out.append("missing-node=\(name) named-by=none")
            }
            for line in naming {
                out.append("missing-node=\(name) named-by=\(OpenUILang.statementID(of: line) ?? "?") "
                           + "text=\(line.prefix(600))")
            }
        }
        return out
    }

    // MARK: - Open

    private func open(events: [JournalEvent]) {
        let replayed = CanvasReplay.state(from: events)
        replaySkipped = replayed.skipped
        document = CanvasDocument(objects: replayed.objects)
        editableHistory = EditableHistory.build(from: events)
        contextMirror.reset(objects: Array(document.objects.values), journal: events)
        syncIslands()
        mintMissingDefaults()
        refitSavedShapes()
        hideRetiredTalkIsland()

        // No push here: the island has no page yet; `islandHost.onReady` renders at each page that arrives.
    }

    // MARK: - Minting

    /// Presence is judged by island type, not id: older boards keep their sketch under a foreign
    /// id. Idempotent because every mint is journaled.
    private func mintMissingDefaults() {
        for entry in NativeIslandCatalog.defaultMinted where island(ofType: entry.type) == nil {
            mint(entry)
        }
    }

    /// Housekeeping, not an edit: the object keeps its author, so the model is never told it moved
    /// the person's shapes. Idempotent.
    private func refitSavedShapes() {
        for object in BoardRefit.refit(Array(document.objects.values)) {
            _ = applyJournaled(CanvasWrite(op: .update(object), baseRevision: object.revision, author: object.author,
                                           journalAuthor: CanvasWrite.refitJournalAuthor))
        }
    }

    @discardableResult
    private func mint(_ entry: NativeIslandCatalog.Entry) -> ApplyResult {
        let island = CanvasObject(
            id: entry.objectID,
            kind: .island,
            frame: entry.defaultFrame,
            // Stamped onto the object so a person's rename survives; the catalog supplies only the default.
            label: entry.title,
            author: .model,
            island: CanvasObject.IslandPayload(minimized: false, islandType: entry.type)
        )
        return applyJournaled(CanvasWrite(op: .create(island), baseRevision: nil, author: .model))
    }

    /// Lowest id wins when a board carries two of a type: arbitrary but stable.
    private func island(ofType type: String) -> CanvasObject? {
        document.objects.values
            .filter { $0.kind == .island && $0.island?.islandType == type }
            .min { $0.id < $1.id }
    }

    // MARK: - Local previews

    /// A lookup over persisted canvas truth, so it survives coordinator reconstruction.
    public func preview(forTaskID taskID: String) -> CanvasObject? {
        previewIslands
            .filter { $0.island?.preview?.taskID == taskID }
            .min { $0.id < $1.id }
    }

    /// Routes are not collapsed to an origin: `/` and `/storybook` are two useful previews.
    public func preview(projectPath: String, url: URL) -> CanvasObject? {
        guard let canonicalURL = try? PreviewURLPolicy.validatedURL(url) else { return nil }
        return previewIslands
            .filter {
                $0.island?.preview?.projectPath == projectPath
                    && $0.island?.preview?.url == canonicalURL
            }
            .min { $0.id < $1.id }
    }

    /// Two recipes with one key share a unit, so they share an island too.
    public func preview(forRecipeKey key: ServeKey) -> CanvasObject? {
        previewIslands
            .filter {
                guard let preview = $0.island?.preview, let recipe = preview.recipe,
                      let projectPath = preview.projectPath else { return false }
                return (try? recipe.resolved(projectRoot: projectPath).key) == key
            }
            .min { $0.id < $1.id }
    }

    /// No host is created: Preview's native WebKit view has no OpenUI bridge.
    public func previewDescriptor(for islandID: String) -> PreviewDescriptor? {
        document[islandID]?.island?.islandType == NativeIslandCatalog.preview.type
            ? document[islandID]?.island?.preview
            : nil
    }

    @discardableResult
    public func registerPreview(
        url: String,
        title: String,
        projectPath: String? = nil,
        taskID: String? = nil,
        viewport: PreviewViewport = .desktop,
        trust: PreviewTrust = .local,
        recipe: ServeRecipe? = nil,
        islandID: String? = nil,
        author: CanvasObject.Author = .user,
        size: BoardSize? = nil
    ) throws -> CanvasObject {
        let descriptor = try PreviewDescriptor(
            url: url, title: title, projectPath: projectPath, taskID: taskID,
            viewport: viewport, trust: trust, recipe: recipe
        )
        if let taskID, let existing = preview(forTaskID: taskID) {
            return try updatePreview(existing.id, descriptor: descriptor, author: author)
        }
        // A served preview is matched by recipe key, never URL: its port can be reused.
        if recipe == nil, let projectPath, let existing = preview(projectPath: projectPath, url: descriptor.url) {
            return try updatePreview(existing.id, descriptor: descriptor, author: author)
        }

        // A caller-chosen id names the same island on every open, so a second open updates it.
        if let islandID, document[islandID] != nil {
            return try updatePreview(islandID, descriptor: descriptor, author: author)
        }
        let id = islandID ?? taskID.map { "preview-\($0)" } ?? "preview-\(UUID().uuidString)"
        guard document[id] == nil else { throw PreviewCoordinatorError.identifierCollision(id) }
        let entry = NativeIslandCatalog.preview
        let frame = frameForNewIsland(id: id, type: entry.type, size: size ?? entry.defaultFrame.size, parent: nil,
                                      document: nil)
        let object = CanvasObject(
            id: id,
            kind: .island,
            frame: frame,
            label: title,
            author: author,
            island: CanvasObject.IslandPayload(
                minimized: false, islandType: entry.type, preview: descriptor
            )
        )
        guard case .applied = applyJournaled(
            CanvasWrite(op: .create(object), baseRevision: nil, author: author)
        ) else { throw PreviewCoordinatorError.identifierCollision(id) }
        noteMinted(id)
        return document[id]!
    }

    @discardableResult
    public func revealPreview(
        url: String,
        title: String,
        projectPath: String? = nil,
        taskID: String? = nil,
        viewport: PreviewViewport = .desktop,
        trust: PreviewTrust = .local,
        islandID: String? = nil,
        author: CanvasObject.Author = .user,
        size: BoardSize? = nil
    ) throws -> CanvasObject {
        let preview = try registerPreview(
            url: url, title: title, projectPath: projectPath, taskID: taskID,
            viewport: viewport, trust: trust, islandID: islandID, author: author, size: size
        )
        if preview.island?.minimized == true {
            frameController.toggleMinimized(id: preview.id)
        }
        canvas.reveal(preview.id)
        return preview
    }

    @discardableResult
    public func revealBrowserTab(
        url: URL = PreviewBrowserURLPolicy.home,
        author: CanvasObject.Author = .user
    ) throws -> CanvasObject {
        try revealPreview(
            url: url.absoluteString,
            title: url.host ?? "Browser",
            viewport: .desktop,
            trust: .browser,
            islandID: "browser-\(UUID().uuidString)",
            author: author
        )
    }

    @discardableResult
    public func revealIsland(_ id: String) -> Bool {
        guard let object = document[id], object.kind == .island else { return false }
        if object.island?.minimized == true {
            frameController.toggleMinimized(id: id)
        }
        if let held = canvas.presentedIslandID ?? canvas.focusedIslandID, held != id {
            canvas.unfocus("another island revealed")
        }
        return canvas.reveal(id)
    }

    @discardableResult
    public func addPastedText(_ text: String, title: String, id: String) throws -> CanvasObject {
        if let existing = document[id] { return existing }
        let entry = NativeIslandCatalog.pastedText
        let object = CanvasObject(
            id: id, kind: .island,
            frame: frameOutsideTaskAreas(size: entry.defaultFrame.size, parent: nil),
            label: title, author: .user,
            island: .init(minimized: false, islandType: entry.type, pastedText: text)
        )
        guard case .applied = applyJournaled(
            CanvasWrite(op: .create(object), baseRevision: nil, author: .user)
        ) else { throw ImageCoordinatorError.identifierCollision }
        canvas.reveal(object.id)
        return document[object.id]!
    }

    @discardableResult
    public func addGitHubCard(url: URL, title: String, id: String) throws -> CanvasObject {
        if let existing = document[id] { return existing }
        let entry = NativeIslandCatalog.github
        let object = CanvasObject(
            id: id, kind: .island,
            frame: frameOutsideTaskAreas(size: entry.defaultFrame.size, parent: nil),
            label: title, author: .user,
            island: .init(minimized: false, islandType: entry.type, github: GitHubCard(url: url))
        )
        guard case .applied = applyJournaled(
            CanvasWrite(op: .create(object), baseRevision: nil, author: .user)
        ) else { throw ImageCoordinatorError.identifierCollision }
        canvas.reveal(object.id)
        return document[object.id]!
    }

    public func setGitHubSnapshot(_ snapshot: GitHubSnapshot, islandID: String) throws {
        guard var object = document[islandID], var payload = object.island,
              payload.islandType == NativeIslandCatalog.github.type, var card = payload.github
        else { throw PreviewCoordinatorError.previewNotFound(islandID) }
        card.snapshot = snapshot
        payload.github = card
        object.island = payload
        object.label = snapshot.heading
        guard case .applied = applyJournaled(
            CanvasWrite(op: .update(object), baseRevision: object.revision, author: .user)
        ) else { throw PreviewCoordinatorError.previewNotFound(islandID) }
    }

    @discardableResult
    public func addImage(data: Data, filename: String, size: BoardSize, id: String? = nil) throws -> CanvasObject {
        guard !data.isEmpty else { throw ImageCoordinatorError.emptyData }
        if let id, let existing = document[id] { return existing }
        let entry = NativeIslandCatalog.image
        let sourceSize = size.width > 0 && size.height > 0 ? size : entry.defaultFrame.size
        let scale = min(1, entry.defaultFrame.width / sourceSize.width, entry.defaultFrame.height / sourceSize.height)
        let frameSize = BoardSize(
            width: max(entry.minSize.width, sourceSize.width * scale),
            height: max(entry.minSize.height, sourceSize.height * scale)
        )
        let object = CanvasObject(
            id: id ?? "image-\(UUID().uuidString)", kind: .island,
            frame: frameOutsideTaskAreas(size: frameSize, parent: nil),
            label: filename, author: .user,
            island: .init(minimized: false, islandType: entry.type,
                          imageData: data, imageFilename: filename)
        )
        guard case .applied = applyJournaled(
            CanvasWrite(op: .create(object), baseRevision: nil, author: .user)
        ) else { throw ImageCoordinatorError.identifierCollision }
        canvas.reveal(object.id)
        return document[object.id]!
    }

    @discardableResult
    public func updatePreview(
        _ islandID: String,
        url: String,
        title: String,
        projectPath: String? = nil,
        taskID: String? = nil,
        viewport: PreviewViewport = .desktop,
        recipe: ServeRecipe? = nil,
        author: CanvasObject.Author = .user
    ) throws -> CanvasObject {
        try updatePreview(
            islandID,
            descriptor: PreviewDescriptor(
                url: url, title: title, projectPath: projectPath, taskID: taskID, viewport: viewport,
                recipe: recipe
            ),
            author: author
        )
    }

    /// Persists only the viewport preference; loading state is transient UI.
    @discardableResult
    public func updatePreviewViewport(
        _ islandID: String,
        viewport: PreviewViewport,
        author: CanvasObject.Author = .user
    ) throws -> CanvasObject {
        guard var descriptor = previewDescriptor(for: islandID) else {
            throw PreviewCoordinatorError.previewNotFound(islandID)
        }
        descriptor.viewport = viewport
        return try updatePreview(islandID, descriptor: descriptor, author: author)
    }

    @discardableResult
    public func repointPreview(
        _ islandID: String,
        url: URL,
        author: CanvasObject.Author = .user
    ) throws -> CanvasObject {
        guard let old = previewDescriptor(for: islandID) else {
            throw PreviewCoordinatorError.previewNotFound(islandID)
        }
        let descriptor = try PreviewDescriptor(
            url: url, title: old.title, projectPath: old.projectPath, taskID: old.taskID,
            viewport: old.viewport, trust: old.trust, recipe: old.recipe
        )
        return try updatePreview(islandID, descriptor: descriptor, author: author)
    }

    public func hasPreview(taskIDPrefix: String) -> Bool {
        previewIslands.contains { $0.island?.preview?.taskID?.hasPrefix(taskIDPrefix) == true }
    }

    private var previewIslands: [CanvasObject] {
        document.objects.values.filter {
            $0.kind == .island && $0.island?.islandType == NativeIslandCatalog.preview.type
        }
    }

    private func updatePreview(
        _ islandID: String,
        descriptor: PreviewDescriptor,
        author: CanvasObject.Author
    ) throws -> CanvasObject {
        guard var object = document[islandID], var payload = object.island,
              payload.islandType == NativeIslandCatalog.preview.type
        else { throw PreviewCoordinatorError.previewNotFound(islandID) }
        guard payload.preview != descriptor || object.label != descriptor.title else { return object }
        payload.preview = descriptor
        object.island = payload
        object.label = descriptor.title
        guard case .applied = applyJournaled(
            CanvasWrite(op: .update(object), baseRevision: object.revision, author: author)
        ) else { throw PreviewCoordinatorError.previewNotFound(islandID) }
        return document[islandID]!
    }

    // MARK: - The debug island

    /// Minted on first show, minimized (never deleted) on hide so its dragged frame survives; idempotent.
    public func setDebugIslandVisible(_ on: Bool) {
        let entry = NativeIslandCatalog.debug

        guard var existing = island(ofType: entry.type) else {
            if on { mint(entry) }
            return
        }

        guard var payload = existing.island, payload.minimized == on else { return }
        payload.minimized = !on
        existing.island = payload
        _ = applyJournaled(
            CanvasWrite(op: .update(existing), baseRevision: existing.revision, author: .model)
        )
    }

    // MARK: - The retired talk island

    /// Minimizes a leftover `talk` island on older boards. Idempotent.
    private func hideRetiredTalkIsland() {
        guard var existing = island(ofType: NativeIslandCatalog.talk.type),
              var payload = existing.island, !payload.minimized
        else { return }
        payload.minimized = true
        existing.island = payload
        _ = applyJournaled(
            CanvasWrite(op: .update(existing), baseRevision: existing.revision, author: .model)
        )
    }

    // MARK: - Island → document (the lift)

    /// `async` so a test can await the whole apply-journal-ingest sequence.
    public func handleIslandChange(
        elements: [IslandElement],
        appStateVersion: Int?,
        appState: IslandScene.AppState? = nil,
        elementsJSON: String? = nil
    ) async {
        // Excalidraw keeps deleted elements with `isDeleted: true`; lifting one would re-create it
        // on remount, so deletions become journaled `.delete`s.
        let liveElements = elements.filter { !$0.isDeleted }
        let deletedElements = elements.filter(\.isDeleted)
        sketchElements = liveElements.map(\.mappable)
        // A batch without a camera may follow a move it did not report.
        sketchCameraReported = appState?.isUsable == true
        let lifted = ElementMapping.lift(sketchElements)
        decorationsSkipped += lifted.decorations.count
        // Distinguishes an all-decoration batch from a batch that never arrived.
        Trace.line(
            "island lift: \(elements.count) element(s) -> "
            + "\(lifted.objects.count) object(s), \(lifted.decorations.count) decoration(s)"
        )

        // Batch labels on top: a batch can connect two shapes it also just created.
        var labels: [String: String] = [:]
        for object in document.objects.values {
            if let label = object.label { labels[object.id] = label }
        }
        for object in lifted.objects {
            if let label = object.label { labels[object.id] = label }
        }
        narration.record(labels: labels)

        let liftedFrames = Dictionary(lifted.objects.map { ($0.id, $0.frame) }, uniquingKeysWith: { a, _ in a })
        var draggedContainers: [String: BoardSize] = [:]
        var movedByPerson = Set<String>()

        // Classified before the merge, which keeps the document's style, so the page's colours are read here.
        var edits: [Decide.BoardEdit] = []
        let pageColours = Self.pageColours(liveElements)
        let groups = document.objects.values
            .filter { Self.isWalkContainer($0) || $0.kind == .group }
            .map { group -> CanvasObject in
                var moved = group
                moved.frame = liftedFrames[group.id] ?? group.frame
                return moved
            }
            .sorted { $0.id < $1.id }

        var lateEchoes = 0
        for object in lifted.objects {
            // An island-kind lift is a stamp echo at best, so it never becomes a write.
            if object.kind == .island { continue }

            let existing = document[object.id]
            // A late echo of Canvas's own push is not written, journaled, narrated or answered.
            if let existing, isLateCanvasEcho(object, existing: existing) {
                Trace.line("island lift: \(object.id) is a late echo of a scene Canvas pushed; Canvas's own edit, "
                           + "not the person's")
                lateEchoes += 1
                continue
            }
            let candidate: CanvasObject
            if var merged = existing {
                // The island speaks only for geometry, labels, kind and edge topology; the rest keeps the document's values.
                merged.kind = object.kind
                // An edge's stored frame is never laid out (always `.zero`); only topology and label say it changed.
                let isEdge = object.kind == .edge
                let personMovedObject = !isEdge && merged.frame != object.frame
                if personMovedObject { movedByPerson.insert(object.id) }
                if personMovedObject, Self.isWalkContainer(existing), merged.frame.size == object.frame.size {
                    draggedContainers[object.id] = BoardSize(width: object.frame.minX - merged.frame.minX,
                                                          height: object.frame.minY - merged.frame.minY)
                }
                if personMovedObject, let parent = merged.parentID, let container = document[parent],
                   Self.isWalkContainer(container),
                   !object.frame.intersects(liftedFrames[parent] ?? container.frame) {
                    Trace.line("island lift: \(object.id) dragged out of container \(parent)")
                    merged.parentID = nil
                }
                if !isEdge { merged.frame = object.frame }
                // Bound text comes back word-wrapped, so labels compare with whitespace collapsed.
                let personRenamed = !Self.sameLabel(merged.label, object.label)
                if personRenamed { merged.label = object.label }
                var personRewired = false
                if isEdge, var incoming = object.edge {
                    if Self.sameLabel(incoming.edgeLabel, merged.edge?.edgeLabel) {
                        incoming.edgeLabel = merged.edge?.edgeLabel
                    } else {
                        personRewired = true
                    }
                    if incoming.from != merged.edge?.from || incoming.to != merged.edge?.to {
                        personRewired = true
                    }
                    merged.edge = incoming
                }
                // A changed frame, label or edge on a model object is the person's edit; recording it keeps a later reflow from undoing it.
                merged.author = (personMovedObject || personRenamed || personRewired)
                    ? .user : object.author
                if let existing {
                    edits += personEdits(before: existing, after: merged, labels: labels, groups: groups,
                                         page: pageColours[object.id])
                }
                // Echo guard: a merge that changed nothing is the page repeating the pushed scene.
                if merged == existing { continue }
                candidate = merged
            } else {
                candidate = object
                if object.author == .user {
                    edits += personEdits(before: nil, after: object, labels: labels, groups: groups,
                                         page: pageColours[object.id])
                }
            }

            narration.record(before: existing, id: object.id)
            let write = CanvasWrite(
                op: existing == nil ? .create(candidate) : .update(candidate),
                baseRevision: existing?.revision,
                author: candidate.author
            )
            let result = applyJournaled(write)
            if case .applied(let revision) = result {
                Trace.line(
                    "island lift: journaled \(object.kind) \(object.id) at revision \(revision)"
                )
                // Once the person's edit is in, no earlier Canvas shape counts as an echo (a Cmd+Z back to it is theirs).
                if candidate.author == .user { recentCanvasShapes[object.id] = nil }
            }
            if case .applied = result, let after = document[object.id] {
                // The coalescer filters model-authored objects itself.
                await coalescer.ingest(after)
            }
        }

        await carryMembers(of: draggedContainers, movedInBatch: movedByPerson)
        edits += await applyIslandDeletions(deletedElements)
        if lateEchoes > 0 { pushScene() }
        if !edits.isEmpty {
            onPersonEdit?(edits)
            boardEvents?.publish(.personEdited(edits), board: boardID)
        }

        // The whole page state is stored whatever the lift recognised, so the drawing is never lost.
        persistScene(elements: elements, elementsJSON: elementsJSON, appState: appState)
    }

    /// A member the person moved in the same batch stays where they put it; the page is told, since
    /// it moved only the box.
    private func carryMembers(of containers: [String: BoardSize], movedInBatch moved: Set<String>) async {
        guard !containers.isEmpty else { return }
        var carried = false
        for (containerID, delta) in containers {
            let members = document.objects.values
                .filter { $0.parentID == containerID && $0.kind != .island }
                .sorted { $0.id < $1.id }
            for var member in members {
                if moved.contains(member.id) { continue }
                let before = member
                member.frame = member.frame.offsetBy(dx: delta.width, dy: delta.height)
                narration.record(before: before, id: member.id)
                let result = applyJournaled(CanvasWrite(op: .update(member), baseRevision: before.revision,
                                                        author: .user))
                if case .applied = result, let after = document[member.id] {
                    carried = true
                    await coalescer.ingest(after)
                }
            }
            Trace.line("island lift: container \(containerID) carried \(members.count) member(s)")
        }
        if carried { pushScene() }
    }

    /// Whitespace is removed, not only collapsed: a narrow node wraps inside a word ("Star\nt").
    static func sameLabel(_ a: String?, _ b: String?) -> Bool {
        func normalized(_ s: String?) -> String? {
            s.map { $0.filter { !$0.isWhitespace } }
        }
        return normalized(a) == normalized(b)
    }

    private static func isWalkContainer(_ object: CanvasObject?) -> Bool {
        object?.kind == .node && object?.style.shape == DrawPlanner.containerShape
    }

    private func freeMembers(of containerID: String, except deleted: Set<String>) {
        let members = document.objects.values
            .filter { $0.parentID == containerID && !deleted.contains($0.id) }
            .sorted { $0.id < $1.id }
        for var member in members {
            let revision = member.revision
            member.parentID = nil
            _ = applyJournaled(CanvasWrite(op: .update(member), baseRevision: revision, author: .user))
        }
        if !members.isEmpty {
            Trace.line("island lift: container \(containerID) deleted, \(members.count) member(s) freed")
        }
    }

    /// Naming follows `mergedSceneJSON`. A deleted node takes its edges and notes with it, so no
    /// edge dangles.
    @discardableResult
    private func applyIslandDeletions(_ deleted: [IslandElement]) async -> [Decide.BoardEdit] {
        guard !deleted.isEmpty else { return [] }
        var targets: [String] = []
        for element in deleted {
            let objectID: String?
            switch (element.customData?["id"], element.type) {
            case (let stamped?, _):
                objectID = stamped
            case (nil, "rectangle"), (nil, "ellipse"), (nil, "arrow"):
                objectID = ElementMapping.mintedID(for: element.id)
            default:
                objectID = nil
            }
            if let objectID, !targets.contains(objectID) { targets.append(objectID) }
        }

        var labels: [String: String] = [:]
        for object in document.objects.values {
            if let label = object.label { labels[object.id] = label }
        }
        var edits: [Decide.BoardEdit] = []
        var pending = targets
        var seen: Set<String> = []
        while let id = pending.first {
            pending.removeFirst()
            guard seen.insert(id).inserted else { continue }
            guard let object = document[id], object.kind != .island else { continue }
            if object.kind == .node {
                for other in document.objects.values {
                    let dangling = (other.kind == .edge && (other.edge?.from == id || other.edge?.to == id))
                        || (other.kind == .note && other.parentID == id)
                    if dangling { pending.append(other.id) }
                }
            }
            narration.record(before: object, id: id)
            let result = applyJournaled(
                CanvasWrite(op: .delete(id: id), baseRevision: object.revision, author: .user)
            )
            if case .applied = result, Self.isWalkContainer(object) {
                freeMembers(of: id, except: Set(targets))
            }
            if case .applied = result, targets.contains(id) {
                let kind = BoardEditClassifier.deletedKind(object)
                edits.append(traced(Decide.BoardEdit(
                    address: Address(surface: sketchIslandID, part: id), kind: kind,
                    words: BoardEditClassifier.words(kind, before: object, after: object, labels: labels))))
            }
            if case .applied(let revision) = result {
                Trace.line("island lift: journaled delete \(id) at revision \(revision)")
                // Joins the same coalesced batch as a tombstone, so a delete plus a move speak as one sentence.
                await coalescer.ingestDeletion(object)
            }
        }
        return edits
    }

    /// A colour counts as changed only when it is neither Canvas's drawing colour nor the page's last one.
    private func personEdits(before: CanvasObject?, after: CanvasObject, labels: [String: String],
                             groups: [CanvasObject], page: BoardEditClassifier.Colours?) -> [Decide.BoardEdit] {
        let last = lastPageColours[after.id]
        if let page { lastPageColours[after.id] = page }
        var previous: BoardEditClassifier.Colours?
        if let page, let before {
            let drawn = ElementMapping.renderedColours(of: before)
            previous = (drawn.map { $0 == page } ?? false) ? page : (last ?? drawn)
        }
        var kinds = BoardEditClassifier.kinds(before: before, after: after, groups: groups,
                                              previousColours: previous, pageColours: page)
        kinds = kinds.map { walkMoveOnly($0, before: before, after: after, groups: groups) }
        return kinds.map { kind in
            traced(Decide.BoardEdit(
                address: Address(surface: sketchIslandID, part: after.id), kind: kind,
                words: BoardEditClassifier.words(kind, before: before, after: after, labels: labels, groups: groups)))
        }
    }

    /// Dragging a token or a node in or out of a walk container is move-only; it does not reset the
    /// walk.
    private func walkMoveOnly(_ kind: Decide.ChangeKind, before: CanvasObject?, after: CanvasObject,
                              groups: [CanvasObject]) -> Decide.ChangeKind {
        guard let before, kind == .movedIntoGroup || kind == .movedOutOfGroup else { return kind }
        let left = before.parentID.flatMap { document[$0] }
        let joined = BoardEditClassifier.group(containing: after, in: groups)
        let into = Self.isWalkContainer(joined) && joined?.id != left?.id ? joined : nil
        let walkBox = into ?? (kind == .movedOutOfGroup ? left : joined)
        guard Self.isWalkContainer(walkBox) || after.style.shape == DrawPlanner.tokenShape else { return kind }
        func name(_ text: String?) -> String? { text.map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") } }
        let label = name(after.label) ?? after.id
        let thing = after.style.shape == DrawPlanner.tokenShape ? "the token for \(label)" : label
        let box = name(walkBox?.label) ?? "its box"
        let words = into != nil || kind == .movedIntoGroup ? "\(thing) into \(box)" : "\(thing) out of \(box)"
        contextMirror.record(ChangeLog.Event(who: .user, what: .moved, objectID: after.id, label: words, at: Date()))
        Trace.line("walk edit move-only kept id=\(after.id) words=the person moved \(words)")
        return .moved(small: false)
    }

    private func traced(_ edit: Decide.BoardEdit) -> Decide.BoardEdit {
        Trace.line("whiteboard edit: kind=\(edit.kind.traceName) "
                             + (edit.kind.isMeaningChanging ? "meaning-changing" : "cosmetic, no response")
                             + " address=\(edit.address.traceName) words=\(edit.words)")
        return edit
    }

    static func pageColours(_ elements: [IslandElement]) -> [String: BoardEditClassifier.Colours] {
        var out: [String: BoardEditClassifier.Colours] = [:]
        let shapes: Set<String> = ["rectangle", "ellipse", "diamond", "arrow"]
        for element in elements where shapes.contains(element.type)
            && (element.strokeColor != nil || element.backgroundColor != nil) {
            let id: String?
            switch (element.customData?["id"], element.type) {
            case (let stamped?, _): id = stamped
            case (nil, "rectangle"), (nil, "ellipse"), (nil, "arrow"): id = ElementMapping.mintedID(for: element.id)
            default: id = nil
            }
            guard let id, element.containerId == nil else { continue }
            out[id] = .init(stroke: element.strokeColor, background: element.backgroundColor)
        }
        return out
    }

    // MARK: - Scene persistence

    /// Author `.user` but not narrated; coalesced, so the page's re-posts write nothing; compared
    /// on sorted-key JSON.
    private func persistScene(
        elements: [IslandElement],
        elementsJSON: String?,
        appState: IslandScene.AppState?
    ) {
        guard var object = document[sketchIslandID], var payload = object.island
        else { return }

        let json: String?
        if let elementsJSON {
            json = Self.normalizedJSON(elementsJSON)
        } else if let data = try? Self.encoder.encode(elements) {
            // Lossy for a real page, which is why production always carries `elementsJSON`.
            json = String(data: data, encoding: .utf8)
        } else {
            json = nil
        }
        guard let json else { return }

        // A missing viewport keeps the last one; an unusable (NaN) one is dropped so it cannot poison later restores.
        let offered = appState.flatMap { $0.isUsable ? $0 : nil }
        let previous = (payload.scene?.appState).flatMap { $0.isUsable ? $0 : nil }
        let state = offered ?? previous ?? IslandScene.AppState()
        let scene = IslandScene(elementsJSON: json, appState: state)
        guard payload.scene != scene else { return }
        let viewportOnly = payload.scene?.elementsJSON == json

        payload.scene = scene
        object.island = payload
        // A scroll or zoom is not an edit; it is journaled as a view record only.
        if viewportOnly {
            _ = applyJournaled(CanvasWrite(op: .update(object), baseRevision: object.revision,
                                           author: object.author, journalAuthor: Self.viewJournalAuthor))
            Trace.line("island scene: view stored on \(object.id), not an edit")
            return
        }
        let result = applyJournaled(
            CanvasWrite(op: .update(object), baseRevision: object.revision, author: .user)
        )
        if case .applied(let revision) = result {
            Trace.line(
                "island scene: stored \(json.utf8.count) byte(s) on \(object.id) at revision \(revision)"
            )
        }
    }

    private static func normalizedJSON(_ json: String) -> String? {
        guard let data = json.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data),
              JSONSerialization.isValidJSONObject(value),
              let out = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        else { return nil }
        return String(data: out, encoding: .utf8)
    }

    // MARK: - Model writes → scene

    /// A `.stale` verdict neither journals nor renders.
    @discardableResult
    public func applyModelWrite(_ write: CanvasWrite) -> ApplyResult {
        let result = applyJournaled(write)
        if case .applied = result {
            pushScene()
            lightLanding(Self.changedIDs([write], in: document))
        }
        return result
    }

    public var onDocumentChanged: (() -> Void)?

    public var summary: CanvasSummary { CanvasSummary(document: document) }

    /// All-or-nothing: proven on a scratch copy first. Expand/collapse must name the node, since
    /// lighting its children would scroll past the container.
    @discardableResult
    public func applyModelWriteBatch(_ writes: [CanvasWrite], focus: [String]? = nil) -> BatchResult {
        var probe = document
        if case let .stale(currents) = probe.applyBatch(writes) {
            return .stale(currents)
        }
        let results = writes.map { applyJournaled($0) }
        pushScene()
        lightLanding(focus ?? Self.changedIDs(writes, in: document))
        return .applied(results)
    }

    /// Called after the scene push, so the page shows elements it already has. The person's edits never come here.
    private func lightWhatChanged(_ elementIDs: [String]?) {
        guard let elementIDs, !elementIDs.isEmpty else { return }
        showParts(elementIDs.map { Address(surface: sketchIslandID, part: $0) }, emphasis: .highlight)
    }

    /// Only cues parked for elements this write drew light. While cue glows are kept, what changed
    /// is only scrolled to, since a `show` without `keep` would wipe them.
    private func lightLanding(_ changed: [String]?) {
        if let changed { contextMirror.whiteboardLit(changed) }
        let due = takeDueParkedCues()
        if !due.isEmpty {
            canvas.show(Address(surface: sketchIslandID))
            lightCues(due)
        } else if walkCameraIDs != nil, let changed, !changed.isEmpty {
            lightWalkStep(changed)
        } else if keptCueIDs.isEmpty {
            lightWhatChanged(changed)
        } else if let changed, !changed.isEmpty {
            Trace.line("canvas landing scrolled only: blocks=\(changed.joined(separator: ","))"
                + " cues kept=\(keptCueIDs.joined(separator: ","))")
            islandHost.send(changed.count == 1 ? .show(blockID: changed[0], emphasis: .none, keep: true)
                                               : .showMany(blockIDs: changed, emphasis: .none, keep: true))
        }
    }

    // MARK: - Whiteboard cues

    /// A cue waits until its element is drawn, at most 8 s.
    public static let cueParkWindow: Duration = .seconds(8)

    public var cueParkSleep: @Sendable (Duration) async -> Void = { try? await sleepWithoutStalling(for: $0) }

    private struct ParkedCue {
        let token: UUID
        let part: String
        let at: ContinuousClock.Instant
        let expiry: Task<Void, Never>
    }

    private var parkedCues: [ParkedCue] = []

    public private(set) var keptCueIDs: [String] = []

    /// A new reply clears these; a barge-in keeps them.
    public private(set) var keptIslandCues: [String: [String]] = [:]

    public var parkedCueParts: [String] { parkedCues.map(\.part) }

    /// The registry sets itself here when it registers this coordinator.
    weak var boardEvents: CanvasCoordinatorRegistry?

    public var onPersonEdit: (@MainActor ([Decide.BoardEdit]) -> Void)?
    public var personEditNotes: [Address: String] = [:]
    /// A drawing period runs on this board (`EditResponseGate`).
    public var drawingPeriod = false {
        didSet { if oldValue, !drawingPeriod { drawingPeriodEndedAt = Date() } }
    }
    /// A turn routed to a task right after a drawing period links the whiteboard to it.
    public private(set) var drawingPeriodEndedAt: Date?
    public var personDrawingWords: [String] = []

    func publishDrawingSpeech(_ event: BoardEvent) {
        boardEvents?.publish(event, board: boardID)
    }
    private var lastPageColours: [String: BoardEditClassifier.Colours] = [:]

    /// A drawn whiteboard element lights with `keep` so cues accumulate; an undrawn one waits up to
    /// `cueParkWindow`. Returns false for a surface not on the board.
    @discardableResult
    public func showCue(_ labelled: Address) -> Bool {
        let (address, label) = CueLabel.split(labelled)
        // A part of a paused Loop frame rings on the island; the view does not move.
        if let part = address.part, let mark = FrameMarkPart(part: part),
           document[address.surface]?.kind == .island {
            return markFrame(mark, on: address.surface, label: label)
        }
        let sketch = sketchIslandID
        guard address.surface == sketch, let part = address.part else {
            // A flowchart box keeps its glow while explained; the view fits the island.
            if let part = address.part, isFlowBox(part, on: address.surface),
               canvas.show(Address(surface: address.surface), emphasis: .none) {
                Trace.line("canvas show flowchart box \(address.surface) block=\(part) keep=true")
                host(for: address.surface).send(.show(blockID: part, emphasis: .highlight, keep: true))
                keptIslandCues[address.surface, default: []].append(part)
                boardEvents?.publish(.islandCueShown(address), board: boardID)
                return true
            }
            let shown = canvas.show(address, emphasis: .highlight)
            if shown { boardEvents?.publish(.islandCueShown(address), board: boardID) }
            return shown
        }
        guard document[sketch]?.kind == .island else { return false }
        if let object = document[part], object.kind != .island, !object.hidden {
            canvas.show(Address(surface: sketch))
            lightCues([part], label: label)
        } else {
            park(part)
        }
        return true
    }

    /// Lit with `keep` so it stays lit while its words play; the next line's `resetCues` clears it.
    @discardableResult
    public func showKeptCue(_ address: Address) -> Bool {
        guard let part = address.part, address.surface != sketchIslandID,
              document[address.surface]?.kind == .island else { return showCue(address) }
        _ = canvas.show(Address(surface: address.surface), emphasis: .none)
        Trace.line("canvas show island cue \(address.surface) block=\(part) keep=true")
        host(for: address.surface).send(.show(blockID: part, emphasis: .highlight, keep: true))
        keptIslandCues[address.surface, default: []].append(part)
        boardEvents?.publish(.islandCueShown(address), board: boardID)
        return true
    }

    public func walkCamera(hold: Bool, parts: [String]) {
        // The walk player re-holds the camera when steps grow: same walk, the step is reframed.
        if hold, walkCameraIDs != nil {
            refreshWalkCamera(parts: parts)
            return
        }
        // Each walk start or stop is a new generation; a refit pending from before it is dropped.
        walkGeneration += 1
        pendingRefit?.cancel()
        pendingRefit = nil
        guard hold else {
            Trace.line("walk camera released")
            if !walkLitIDs.isEmpty {
                // The camera lets go on any stop, including barge-in; `WalkPlayer` says when the walk ends.
                Trace.line("walk highlight on=- off=\(walkLitIDs.joined(separator: ",")) reason=walk_camera_released")
                walkLitIDs = []
                islandHost.send(.clearShow)
            }
            walkCameraIDs = nil
            walkPictureIDs = nil
            walkFittedBounds = nil
            walkStepOpenUntil = nil
            islandHost.send(.walkCamera(hold: false, blockIDs: []))
            return
        }
        // The walk fits the whole picture: fitting only the steps' elements cut off the rest of the drawing.
        let picture = wholePicture(around: parts)
        walkPictureIDs = picture
        let ids = readableFocus(codeWalkFocus(picture, parts: parts), parts: parts)
        canvas.show(Address(surface: sketchIslandID))
        Trace.line("walk camera fit whole elements=\(ids.count) step_parts=\(parts.count)")
        walkCameraIDs = ids.sorted()
        walkFittedBounds = walkBounds(ids)
        // A walk maximizes the whiteboard whenever that makes the drawing larger.
        if maximizeIfUnreadable(ids, forWalk: true) {
            refitAfterResize(ids, hold: true)
        } else {
            islandHost.send(.walkCamera(hold: true, blockIDs: ids.sorted()))
        }
    }

    func isFlowBox(_ part: String, on surface: String) -> Bool {
        guard let text = document[surface]?.island?.document?.text else { return false }
        let prefix = part + " "
        return text.split(separator: "\n").contains { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix(prefix) || line.hasPrefix(part + "="),
                  let equals = line.firstIndex(of: "=") else { return false }
            guard line[..<equals].trimmingCharacters(in: .whitespaces) == part else { return false }
            return line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces).hasPrefix("FlowNode(")
        }
    }

    private var walkCameraIDs: [String]?
    public var walkHoldsCamera: Bool { walkCameraIDs != nil }
    private var walkPictureIDs: Set<String>?
    private var walkLitIDs: [String] = []

    /// While a walk holds the camera, the step's boxes are lit with `keep` so they stay lit while its line plays.
    private func lightWalkStep(_ ids: [String]) {
        // A non-step write only grows the picture: it moves no camera, so a person's pan is not pulled back.
        let fromStep = walkStepOpenUntil.map { Date() <= $0 } ?? false
        if var picture = walkPictureIDs {
            // A step naming elements of the walk's drawing drawn after the hold grows the picture; another drawing does not.
            let missing = ids.filter { id in
                !picture.contains(id) && document[id].map { $0.kind != .island && !$0.hidden } == true
            }
            if !missing.isEmpty {
                let joined = wholePicture(around: missing)
                let spaces = Set(picture.compactMap(Self.drawingNamespace))
                // A walk that starts on an empty whiteboard takes its first step's drawing as the picture.
                if picture.isEmpty
                    || !joined.isDisjoint(with: picture)
                    || joined.contains(where: { Self.drawingNamespace($0).map(spaces.contains) == true }) {
                    let grown = picture.union(joined)
                    Trace.line("walk camera picture grew \(picture.count)->\(grown.count) step_parts=\(ids.count)")
                    picture = grown
                    walkPictureIDs = grown
                }
            }
            let parts = ids.filter { picture.contains($0) }
            if fromStep, !parts.isEmpty {
                holdWalkFrame(walkStepFrame(parts, picture: picture), reason: "step")
            }
        }
        guard fromStep else {
            Trace.line("walk landing grew picture only ids=\(ids.count) (not a step's edit)")
            return
        }
        let off = walkLitIDs
        if !off.isEmpty { islandHost.send(.clearShow) }
        walkLitIDs = ids
        Trace.line("walk highlight on=\(ids.joined(separator: ",")) off=\(off.isEmpty ? "-" : off.joined(separator: ","))")
        islandHost.send(ids.count == 1 ? .show(blockID: ids[0], emphasis: .highlight, keep: true)
                                       : .showMany(blockIDs: ids, emphasis: .highlight, keep: true))
    }
    private func refreshWalkCamera(parts: [String]) {
        let before = walkPictureIDs ?? []
        let picture = wholePicture(around: parts).union(before.filter { document[$0] != nil })
        walkPictureIDs = picture
        Trace.line("walk camera refresh picture=\(before.count)->\(picture.count) step_parts=\(parts.count)")
        // A refresh never maximizes (that undoes the person's resize) and, once a step is lit, does not move the camera.
        guard walkLitIDs.isEmpty else { return }
        holdWalkFrame(readableFocus(codeWalkFocus(picture, parts: parts), parts: parts), reason: "refresh")
    }

    /// A landing shortly after the end still counts, for a write the drawer finished just before.
    private var walkStepOpenUntil: Date?
    public func walkStepApplying(_ applying: Bool) {
        walkStepOpenUntil = applying ? .distantFuture : Date().addingTimeInterval(0.75)
    }

    /// A title or readout step frames the whole picture again.
    private func walkStepFocus(_ parts: [String], picture: Set<String>) -> Set<String> {
        Self.walkStepNeedsOverview(parts, in: document)
            ? picture : readableFocus(codeWalkFocus(picture, parts: parts), parts: parts)
    }

    /// A step frames the whole picture so far and only grows it, so the drawing does not jump
    /// between steps. A picture too large to read narrows to the step.
    private func walkStepFrame(_ parts: [String], picture: Set<String>) -> Set<String> {
        let whole = codeWalkFocus(picture, parts: parts)
        let readable = readableFocus(whole, parts: parts)
        guard readable == whole else { return walkStepFocus(parts, picture: picture) }
        return whole.union((walkCameraIDs ?? []).filter { document[$0] != nil })
    }

    private func walkBounds(_ ids: Set<String>) -> BoardRect? {
        let frames = ids.compactMap { document[$0] }.filter { $0.kind != .island && !$0.hidden }.map(\.frame)
            .filter { !$0.isNull && !$0.isInfinite && ($0.width > 0 || $0.height > 0) }
        guard let first = frames.first else { return nil }
        return frames.dropFirst().reduce(first) { $0.union($1) }
    }

    private var walkFittedBounds: BoardRect?

    /// One animated page fit inside the whiteboard (`walkFit` in main.jsx); waits for a maximized island's layout.
    private func holdWalkFrame(_ focus: Set<String>, reason: String) {
        guard !focus.isEmpty, Set(walkCameraIDs ?? []) != focus else { return }
        // A frame already inside the fitted view needs no move.
        if let shown = walkFittedBounds, let next = walkBounds(focus),
           shown.insetBy(dx: -4, dy: -4).contains(next), Set(walkCameraIDs ?? []).isSubset(of: focus) {
            walkCameraIDs = focus.sorted()
            Trace.line("walk camera \(reason) kept elements=\(focus.count) (inside the fitted view)")
            return
        }
        walkCameraIDs = focus.sorted()
        walkFittedBounds = walkBounds(focus)
        if pendingRefit != nil {
            refitAfterResize(focus, hold: true)
        } else {
            fit(focus, hold: true)
        }
        Trace.line("walk camera \(reason) fit elements=\(focus.count) active_example=\(walkPictureIDs?.count ?? 0)")
    }

    func walkNeighbours(of parts: [String], in picture: Set<String>) -> Set<String> {
        let own = Set(parts)
        var near = Set<String>()
        for object in document.objects.values where object.kind == .edge && picture.contains(object.id) {
            guard let edge = object.edge else { continue }
            if own.contains(object.id) || own.contains(edge.from) || own.contains(edge.to) {
                near.formUnion([object.id, edge.from, edge.to])
            }
        }
        return near.intersection(picture)
    }

    static func walkStepNeedsOverview(_ ids: [String], in document: CanvasDocument) -> Bool {
        !ids.isEmpty && ids.allSatisfy { id in
            guard let object = document[id] else { return false }
            return object.kind == .note || object.style.shape == DrawPlanner.tableTitleShape
        }
    }

    private var walkGeneration = 0
    private var pendingRefit: Task<Void, Never>?

    /// Includes Canvas's last write when it touches the drawing and every element of the drawing's
    /// id namespace, so a token row never stands for the picture.
    func wholePicture(around parts: [String]) -> Set<String> {
        let seeds = parts.filter { document[$0] != nil }
        var ids = drawingIDs(around: seeds)
        let lit = drawingIDs(around: contextMirror.lastWhiteboardLit.filter { document[$0] != nil })
        if seeds.isEmpty || !lit.isDisjoint(with: ids) { ids.formUnion(lit) }
        let spaces = Set(ids.compactMap(Self.drawingNamespace))
        guard !spaces.isEmpty else { return ids }
        var grown = ids
        for object in document.objects.values
        where object.kind != .island && !object.hidden && !grown.contains(object.id) {
            if let space = Self.drawingNamespace(object.id), spaces.contains(space) { grown.insert(object.id) }
        }
        return grown.count == ids.count ? ids : drawingIDs(around: Array(grown))
    }

    /// Smallest scale a walked code block is read at.
    static let minReadableCodeScale: Double = 0.8

    /// When the whole picture would show below `minReadableCodeScale` even maximized, fits the code
    /// block, its rows and the elements the steps light.
    func codeWalkFocus(_ ids: Set<String>, parts: [String]) -> Set<String> {
        // The code block's id has no drawing namespace, so a code block next to the walked drawing is added explicitly.
        var ids = ids
        let picture = ids.compactMap { document[$0] }.filter { $0.kind != .island }.map(\.frame)
            .filter { !$0.isNull && !$0.isInfinite }
        if let first = picture.first {
            let area = picture.dropFirst().reduce(first) { $0.union($1) }.insetBy(dx: -400, dy: -400)
            let spaces = Set(ids.compactMap(Self.drawingNamespace))
            for object in document.objects.values
            where object.style.shape == DrawPlanner.codeBlockShape && !object.hidden && !ids.contains(object.id)
                && area.intersects(object.frame) {
                // Proximity does not make another example's table part of this walk.
                if let space = Self.drawingNamespace(object.id), !spaces.contains(space) { continue }
                ids.insert(object.id)
                for row in document.objects.values where row.parentID == object.id { ids.insert(row.id) }
            }
        }
        let blocks = ids.filter { document[$0]?.style.shape == DrawPlanner.codeBlockShape }
        guard !blocks.isEmpty, canvas.viewportSize.width > 0 else { return ids }
        func bounds(_ set: Set<String>) -> BoardRect? {
            let frames = set.compactMap { document[$0] }.filter { $0.kind != .island }.map(\.frame)
                .filter { !$0.isNull && !$0.isInfinite && ($0.width > 0 || $0.height > 0) }
            guard let first = frames.first else { return nil }
            return frames.dropFirst().reduce(first) { $0.union($1) }
        }
        let page = BaseCanvasModel.presentationRect(in: canvas.viewportSize).size
        func scale(_ rect: BoardRect) -> Double {
            Self.pageFitFactor * min(page.width / max(1, rect.width),
                                     max(1, page.height - Self.islandChromeHeight) / max(1, rect.height))
        }
        guard let whole = bounds(ids), scale(whole) < Self.minReadableCodeScale else { return ids }
        var focus = Set(blocks)
        for object in document.objects.values where object.parentID.map(blocks.contains) == true {
            focus.insert(object.id)
        }
        for part in parts where document[part] != nil && !focus.contains(part) {
            focus.insert(part)
            if let parent = document[part]?.parentID, ids.contains(parent) { focus.insert(parent) }
        }
        let after = bounds(focus).map(scale) ?? 0
        Trace.line("walk camera fit code+row elements=\(focus.count) whole=\(ids.count)"
                   + " scale_whole=\(String(format: "%.2f", Double(scale(whole))))"
                   + " scale_focus=\(String(format: "%.2f", Double(after)))")
        // When the code and its row still cannot be read, show the code block alone.
        if after < Self.minReadableCodeScale {
            var code = Set(blocks)
            for object in document.objects.values where object.parentID.map(blocks.contains) == true {
                code.insert(object.id)
            }
            let codeScale = bounds(code).map(scale) ?? 0
            if codeScale > after {
                Trace.line("walk camera scale=\(String(format: "%.2f", Double(codeScale))) fit=code_only"
                           + " elements=\(code.count) reason=code+row under \(Self.minReadableCodeScale)")
                return code
            }
        }
        return focus
    }

    /// Evidence: loop runs r23 (radix walk 52%, "go deeper" 30%, BFS "why" 43%).
    static let minReadableWalkScale: Double = 0.7
    /// The smallest on-screen text, in points, the voice may speak about.
    static let minReadableTextPx: Double = 12

    func readableFocus(_ ids: Set<String>, parts: [String]) -> Set<String> {
        guard canvas.viewportSize.width > 0, !parts.isEmpty else { return ids }
        func bounds(_ set: Set<String>) -> BoardRect? {
            let frames = set.compactMap { document[$0] }.filter { $0.kind != .island }.map(\.frame)
                .filter { !$0.isNull && !$0.isInfinite && ($0.width > 0 || $0.height > 0) }
            guard let first = frames.first else { return nil }
            return frames.dropFirst().reduce(first) { $0.union($1) }
        }
        let page = BaseCanvasModel.presentationRect(in: canvas.viewportSize).size
        func scale(_ rect: BoardRect) -> Double {
            Self.pageFitFactor * min(page.width / max(1, rect.width),
                                     max(1, page.height - Self.islandChromeHeight) / max(1, rect.height))
        }
        guard let whole = bounds(ids) else { return ids }
        let wholeScale = scale(whole)
        guard wholeScale < Self.minReadableWalkScale else {
            Trace.line("walk camera scale=\(String(format: "%.2f", Double(wholeScale))) fit=whole")
            return ids
        }
        var focus = Set<String>()
        for part in parts where document[part] != nil {
            focus.insert(part)
            var parent = document[part]?.parentID
            var depth = 0
            while let id = parent, depth < 2, document[id] != nil {
                focus.insert(id)
                parent = document[id]?.parentID
                depth += 1
            }
        }
        for id in Array(focus) where document[id]?.style.shape == DrawPlanner.codeBlockShape {
            for row in document.objects.values where row.parentID == id { focus.insert(row.id) }
        }
        guard let rect = bounds(focus), scale(rect) > wholeScale else {
            Trace.line("walk camera scale=\(String(format: "%.2f", Double(wholeScale))) fit=whole focus=no_gain")
            return ids
        }
        // Neighbours join the frame while it stays readable.
        let near = focus.union(walkNeighbours(of: parts, in: ids))
        if near.count > focus.count, let nearRect = bounds(near), scale(nearRect) >= Self.minReadableWalkScale {
            Trace.line("walk camera scale=\(String(format: "%.2f", Double(scale(nearRect)))) fit=parts+neighbours"
                       + " elements=\(near.count) whole=\(ids.count)"
                       + " scale_whole=\(String(format: "%.2f", Double(wholeScale)))")
            return near
        }
        // Still unreadable, show only the walked parts.
        if scale(rect) < Self.minReadableWalkScale {
            let own = Set(parts.filter { document[$0] != nil })
            if let tight = bounds(own), scale(tight) > scale(rect) {
                Trace.line("walk camera scale=\(String(format: "%.2f", Double(scale(tight)))) fit=parts_only"
                           + " elements=\(own.count) scale_with_holders=\(String(format: "%.2f", Double(scale(rect))))")
                return own
            }
        }
        Trace.line("walk camera scale=\(String(format: "%.2f", Double(scale(rect)))) fit=parts elements=\(focus.count)"
                   + " whole=\(ids.count) scale_whole=\(String(format: "%.2f", Double(wholeScale)))")
        return focus
    }

    /// The minted `d` + four hex characters (`dadcb`, `d086a`), never a model-chosen word (`code`, `node`).
    static func drawingNamespace(_ id: String) -> String? {
        DrawingNamespace.of(id)
    }

    func drawingIDs(around parts: [String]) -> Set<String> {
        var ids = Set(parts.filter { document[$0] != nil })
        var grew = true
        while grew {
            grew = false
            for object in document.objects.values where object.kind != .island && !ids.contains(object.id) {
                let joined: Bool
                if object.kind == .edge, let edge = object.edge {
                    joined = ids.contains(edge.from) || ids.contains(edge.to)
                    if joined { ids.formUnion([edge.from, edge.to]) }
                } else if let parent = object.parentID, ids.contains(parent) {
                    joined = true
                } else {
                    joined = document.objects.values.contains { $0.parentID == object.id && ids.contains($0.id) }
                }
                if joined { ids.insert(object.id); grew = true }
            }
        }
        return ids
    }

    // MARK: - The camera on a drawing

    /// Below this on-screen scale a drawing is unreadable; maximize the whiteboard first.
    public static let minReadableDrawingScale: Double = 0.6
    static let pageFitFactor: Double = 0.9
    /// A 480-point island shows a 447-point page.
    static let islandChromeHeight: Double = 33
    static let resizeSettle: Duration = .milliseconds(400)

    /// Every drawing turn moves the view to the drawing and fits it whole, maximizing the
    /// whiteboard first when it would be unreadable. Empty `around`: Canvas's last write.
    public func focusDrawing(around parts: [String]) {
        let seeds = parts.filter { document[$0] != nil }
        let start = seeds.isEmpty ? contextMirror.lastWhiteboardLit.filter { document[$0] != nil } : seeds
        canvas.show(Address(surface: sketchIslandID), takeCamera: true)
        // Presentation completes after the walk starts; it must not replace the walk's readable selection.
        if let held = walkCameraIDs {
            let ids = Set(held.filter { document[$0] != nil })
            if !ids.isEmpty {
                fit(ids, hold: true)
                Trace.line("drawing camera: kept active walk fit elements=\(ids.count)")
                return
            }
        }
        // Fit the whole picture the elements belong to, not a single named element.
        let ids = wholePicture(around: start)
        guard !ids.isEmpty else {
            Trace.line("drawing camera: no drawing to fit; whiteboard shown")
            return
        }
        let held = walkCameraIDs != nil
        if maximizeIfUnreadable(ids) {
            refitAfterResize(ids, hold: held)
        } else {
            fit(ids, hold: held)
        }
    }

    /// Not held: held and released at once, so later cues may scroll again.
    private func fit(_ ids: Set<String>, hold: Bool) {
        pendingRefit?.cancel()
        pendingRefit = nil
        Trace.line("drawing camera: fit elements=\(ids.count) hold=\(hold)")
        islandHost.send(.walkCamera(hold: true, blockIDs: ids.sorted()))
        if !hold { islandHost.send(.walkCamera(hold: false, blockIDs: [])) }
    }

    private func refitAfterResize(_ ids: Set<String>, hold: Bool) {
        let settle = Self.resizeSettle
        let generation = walkGeneration
        pendingRefit?.cancel()
        pendingRefit = Task { @MainActor [weak self] in
            try? await sleepWithoutStalling(for: settle)
            guard !Task.isCancelled, let self else { return }
            let held = hold && generation == self.walkGeneration && self.walkCameraIDs != nil
            self.pendingRefit = nil
            self.fit(ids, hold: held)
        }
    }

    private func maximizeIfUnreadable(_ ids: Set<String>, forWalk: Bool = false) -> Bool {
        let objects = ids.compactMap { document[$0] }.filter { $0.kind != .island }
        let frames = objects.map(\.frame).filter { !$0.isNull && !$0.isInfinite && ($0.width > 0 || $0.height > 0) }
        guard let first = frames.first, let island = document[sketchIslandID] else { return false }
        let bounds = frames.dropFirst().reduce(first) { $0.union($1) }
        func pageScale(_ size: BoardSize) -> Double {
            let page = BoardSize(width: size.width, height: max(1, size.height - Self.islandChromeHeight))
            return Self.pageFitFactor * min(page.width / max(1, bounds.width), page.height / max(1, bounds.height))
        }
        let presented = canvas.presentedIslandID == sketchIslandID
        let boardZoom = presented ? 1 : canvas.settledViewport.zoom
        let now = boardZoom * pageScale(canvas.displayFrame(of: island).size)
        let line = "drawing camera: bounds=\(Int(bounds.width))x\(Int(bounds.height))"
            + " scale=\(String(format: "%.2f", Double(now))) min=\(Self.minReadableDrawingScale)"
        guard !presented, forWalk || now < Self.minReadableDrawingScale, canvas.viewportSize.width > 0 else {
            Trace.line(line + " maximized=\(presented)")
            return false
        }
        let maximized = pageScale(BaseCanvasModel.presentationRect(in: canvas.viewportSize).size)
        guard maximized > now, presentIsland(sketchIslandID) else {
            Trace.line(line + " maximized=false (no larger)")
            return false
        }
        Trace.line(line + " maximized=true scale_after=\(String(format: "%.2f", Double(maximized)))"
                   + " reason=\(now < Self.minReadableDrawingScale ? "unreadable" : "walk")")
        return true
    }

    /// Only the view moves. Takes the camera from a clicked or full-screen island. False for a part not on the board.
    @discardableResult
    public func showRequested(_ address: Address) -> Bool {
        showRequested(address, reason: "show")
    }

    /// Logs `view moved to=… scale= reason=` once per show; the judge fails a step that claims a show without it.
    @discardableResult
    public func showRequested(_ address: Address, reason: String) -> Bool {
        var moved = showRequestedCore(address)
        // What the voice speaks about is in view with text at 12 px or more; a smaller island
        // section is presented full size, then shown again.
        if address.surface != sketchIslandID, address.part != nil, canvas.presentedIslandID != address.surface,
           13 * canvas.settledViewport.zoom < Self.minReadableTextPx, document[address.surface]?.kind == .island {
            let before = canvas.settledViewport.zoom
            if presentIsland(address.surface) {
                _ = showRequestedCore(address)
                moved = true
                Trace.line("view readable presented=\(address.surface) scale_before=\(String(format: "%.2f", before))"
                           + " text_px_before=\(Int((13 * before).rounded())) reason=\(reason)")
            }
        }
        let inView = moved || canvas.presentedIslandID == address.surface || canvas.isMostlyInView(address.surface)
        if inView {
            let scale = canvas.presentedIslandID == address.surface ? 1.0 : canvas.settledViewport.zoom
            Trace.line("view moved to=\(address.surface)\(address.part.map { "#" + $0 } ?? "")"
                       + " scale=\(String(format: "%.2f", scale)) reason=\(reason) camera=\(moved ? "moved" : "in view")"
                       + " text_px=\(Int((13 * scale).rounded()))")
        }
        return moved
    }

    private func showRequestedCore(_ address: Address) -> Bool {
        guard let surface = document[address.surface], surface.kind == .island else { return false }
        guard let part = address.part else { return canvas.showRequested(address) }
        if address.surface == sketchIslandID {
            guard let object = document[part], object.kind != .island, !object.hidden else { return false }
            guard canvas.showRequested(Address(surface: address.surface))
                    || canvas.isCentredInView(address.surface) else { return false }
            lightCues([part])
            return true
        }
        // A row or item part (`tbl:r2`) names its block's statement before the colon.
        let statement = part.split(separator: ":", maxSplits: 1).first.map(String.init) ?? part
        guard let text = surface.island?.document?.text,
              OpenUILang.statementIDs(in: text).contains(statement) else {
            // A skill island's section anchor (`Part("why", …)`) is shown as its island, scrolled to the section.
            guard let text = surface.island?.document?.text, text.contains("Part(\"\(part)\"") else { return false }
            let moved = canvas.showRequested(Address(surface: address.surface))
            hosts.existingHost(for: address.surface)?.send(.revealAnchor(id: part))
            Trace.line("canvas show \(address.surface)#\(part): section revealed moved=\(moved)")
            return true
        }
        return canvas.showRequested(address)
    }

    /// The reply to the person's drawing lights the element without moving the view when it is on
    /// screen.
    @discardableResult
    public func showInPlace(_ address: Address) -> Bool {
        guard address.surface == sketchIslandID, let part = address.part else { return showRequested(address) }
        guard let object = document[part], object.kind != .island, !object.hidden else { return false }
        let whiteboard = address.surface
        if canvas.isMostlyInView(whiteboard) {
            Trace.line("canvas show \(whiteboard) part=\(part): whiteboard on screen, camera not moved")
        } else {
            guard canvas.showRequested(Address(surface: whiteboard)) || canvas.isCentredInView(whiteboard)
            else { return false }
        }
        // A timed glow, not a kept cue: staging runs before the reply opens, which clears kept cues.
        Trace.line("canvas show whiteboard in place block=\(part) glow=true host=\(islandHost.state)")
        islandHost.send(.showInPlace(blockID: part))
        return true
    }

    /// Kept glows fade only when a new reply opens or the conversation ends; a barge-in keeps them.
    public func resetCues(_ reason: CueReset) {
        boardEvents?.publish(.cuesReset(reason), board: boardID)
        for parked in parkedCues {
            parked.expiry.cancel()
            Trace.line("cue dropped part=\(parked.part) reason=\(reason.rawValue)")
        }
        parkedCues = []
        // A barge-in keeps the laser: the person is still talking about it.
        if reason != .bargeIn, reason != .walkResumed { laser.clear(reason: reason.rawValue) }
        if reason != .bargeIn {
            frameMarkedThisReply = []
            clearFrameMarks(reason: reason.rawValue)
        }
        if reason != .bargeIn, !keptIslandCues.isEmpty {
            for (islandID, parts) in keptIslandCues.sorted(by: { $0.key < $1.key }) {
                Trace.line("canvas show island cues cleared island=\(islandID) blocks=\(parts.joined(separator: ","))"
                           + " reason=\(reason.rawValue)")
                hosts.existingHost(for: islandID)?.send(.clearShow)
            }
            keptIslandCues = [:]
        }
        guard reason != .bargeIn, !keptCueIDs.isEmpty else { return }
        Trace.line(
            "canvas show whiteboard cleared blocks=\(keptCueIDs.joined(separator: ",")) reason=\(reason.rawValue)")
        keptCueIDs = []
        islandHost.send(.clearShow)
    }

    /// A fresh page holds no kept glows; the `clearShow` after the replayed queue stops a cold-queued keep from sticking.
    private func pageReloadedCues() {
        guard !keptCueIDs.isEmpty else { return }
        Trace.line(
            "canvas show whiteboard cleared blocks=\(keptCueIDs.joined(separator: ",")) reason=page reloaded")
        keptCueIDs = []
        islandHost.send(.clearShow)
    }

    // MARK: - C4: frame marks

    public struct WalkFrame: Sendable, Equatable {
        public var islandID: String
        public var statementID: String
        /// 0-based.
        public var frame: Int
        public var ended: Bool
        public var resumes: Bool
        public var at: Date

        public init(islandID: String, statementID: String, frame: Int, ended: Bool, resumes: Bool, at: Date = Date()) {
            self.islandID = islandID
            self.statementID = statementID
            self.frame = frame
            self.ended = ended
            self.resumes = resumes
            self.at = at
        }
    }

    public var walkFrame: WalkFrame?

    private var frameMarks: [String: Set<String>] = [:]
    private var frameMarkedThisReply: Set<String> = []

    public var hasFrameMarks: Bool { frameMarks.values.contains { !$0.isEmpty } }

    private func markFrame(_ part: FrameMarkPart, on island: String, label: String?) -> Bool {
        let key = island + "#" + part.statement
        let adds = frameMarkedThisReply.contains(key)
        frameMarkedThisReply.insert(key)
        frameMarks[island, default: []].insert(part.statement)
        let mark = part.mark(label: label, adds: adds)
        Trace.line("canvas frame mark island=\(island) statement=\(part.statement) frame=\(part.frame + 1)"
                   + " kind=\(part.kind.rawValue) adds=\(adds) label=\(label != nil) lifetime=\(part.lifetime.rawValue)")
        host(for: island).send(.markFrame(mark))
        boardEvents?.publish(.islandCueShown(Address(surface: island, part: part.statement)), board: boardID)
        return true
    }

    /// `nil` island clears every island. The page also clears marks on any `setFrame`.
    public func clearFrameMarks(island: String? = nil, statement: String? = nil, reason: String) {
        for (id, statements) in frameMarks where island == nil || id == island {
            guard !statements.isEmpty else { continue }
            if let statement {
                guard statements.contains(statement) else { continue }
                frameMarks[id]?.remove(statement)
            } else {
                frameMarks[id] = []
            }
            Trace.line("canvas frame marks cleared island=\(id) statement=\(statement ?? "all") reason=\(reason)")
            hosts.existingHost(for: id)?.send(.clearFrameMarks(statementID: statement))
        }
        frameMarks = frameMarks.filter { !$0.value.isEmpty }
    }

    /// Camera behaviour when Bicycle draws on the sketch in the background, not on a drawing turn.
    public enum BackgroundDrawingCamera: Equatable {
        /// Nothing holds the view, so bring the drawing in.
        case take
        case refit
        /// Something holds the person's attention, or this redraws a map already shown: move nothing.
        case stay

        /// A background map must not take the camera from the island the person is reading.
        public static func decide(presented: String?, sketch: String, busy: Bool, firstDraw: Bool) -> Self {
            if presented == sketch { return .refit }
            if presented != nil || busy || !firstDraw { return .stay }
            return .take
        }
    }

    public func drawsNone(of ids: [String]) -> Bool {
        !ids.contains { document[$0] != nil }
    }

    public func placeBackgroundDrawing(_ decision: BackgroundDrawingCamera) {
        Trace.line("drawing camera: background drawing decision=\(decision)")
        switch decision {
        case .take: focusDrawing(around: [])
        case .refit:
            let ids = drawingIDs(around: [])
            if !ids.isEmpty { fit(ids, hold: walkCameraIDs != nil) }
        case .stay: break
        }
    }

    public func backgroundDrawingDecision(busy: Bool, firstDraw: Bool) -> BackgroundDrawingCamera {
        .decide(presented: canvas.presentedIslandID, sketch: sketchIslandID, busy: busy, firstDraw: firstDraw)
    }

    /// The island walk keeps the camera, so the board camera does not move. Undrawn ids are
    /// skipped.
    public func lightSketch(_ ids: [String]) {
        let present = ids.filter { document[$0] != nil }
        guard !present.isEmpty else { return }
        Trace.line("canvas sketch lit by walk blocks=\(present.joined(separator: ","))")
        islandHost.send(present.count == 1 ? .show(blockID: present[0], emphasis: .highlight)
                                           : .showMany(blockIDs: present, emphasis: .highlight))
    }

    private func lightCues(_ parts: [String], label: String? = nil) {
        guard !parts.isEmpty else { return }
        for part in parts where !keptCueIDs.contains(part) { keptCueIDs.append(part) }
        Trace.line(
            "canvas show whiteboard cue blocks=\(parts.joined(separator: ",")) keep=true host=\(islandHost.state)"
                + (label.map { " label_chars=\($0.count)" } ?? ""))
        islandHost.send(parts.count == 1 ? .show(blockID: parts[0], emphasis: .highlight, keep: true, label: label)
                                         : .showMany(blockIDs: parts, emphasis: .highlight, keep: true, label: label))
    }

    private func park(_ part: String) {
        guard !parkedCues.contains(where: { $0.part == part }) else { return }
        let token = UUID()
        let sleep = cueParkSleep
        let window = Self.cueParkWindow
        let expiry = Task { @MainActor [weak self] in
            await sleep(window)
            guard !Task.isCancelled else { return }
            self?.expireParkedCue(token)
        }
        parkedCues.append(ParkedCue(token: token, part: part, at: .now, expiry: expiry))
        Trace.line("cue parked part=\(part)")
    }

    private func expireParkedCue(_ token: UUID) {
        guard let index = parkedCues.firstIndex(where: { $0.token == token }) else { return }
        let parked = parkedCues.remove(at: index)
        Trace.line(
            "cue dropped part=\(parked.part) reason=not drawn waitedMs=\(Self.milliseconds(since: parked.at))")
    }

    private func takeDueParkedCues() -> [String] {
        var due: [String] = []
        parkedCues.removeAll { parked in
            guard let object = document[parked.part], object.kind != .island, !object.hidden else { return false }
            parked.expiry.cancel()
            Trace.line("cue landed part=\(parked.part) waitedMs=\(Self.milliseconds(since: parked.at))")
            due.append(parked.part)
            return true
        }
        return due
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let waited = (ContinuousClock.now - start).components
        return Int(waited.seconds * 1000 + waited.attoseconds / 1_000_000_000_000_000)
    }

    /// A viewport-only scene write is a view record, never an edit.
    public nonisolated static let viewJournalAuthor = CanvasWrite.viewJournalAuthor

    func showParts(_ addresses: [Address], emphasis: Emphasis) {
        let sketch = addresses.filter { $0.surface == sketchIslandID }.compactMap(\.part)
        if !sketch.isEmpty {
            Trace.line("canvas show whiteboard blocks=\(sketch.joined(separator: ",")) host=\(islandHost.state)")
            islandHost.send(sketch.count == 1 ? .show(blockID: sketch[0], emphasis: emphasis)
                                              : .showMany(blockIDs: sketch, emphasis: emphasis))
        }
        for address in addresses where address.surface != sketchIslandID { showPart(address, emphasis: emphasis) }
    }

    func showPart(_ address: Address, emphasis: Emphasis) {
        guard let part = address.part, document[address.surface]?.kind == .island else {
            Trace.line(
                "canvas show dropped: \(address.surface) part=\(address.part ?? "none") is not on the board"
            )
            return
        }
        if address.surface == sketchIslandID {
            Trace.line("canvas show whiteboard block=\(part) host=\(islandHost.state)")
            islandHost.send(.show(blockID: part, emphasis: emphasis))
        } else {
            let host = host(for: address.surface)
            let zoom = canvas.viewport.zoom
            let keepsLive = canvas.keepsLive(address.surface)
            let detail = IslandHostModel.detailLevel(
                zoom: zoom, focused: keepsLive, hasSnapshot: host.lastSnapshotDataURL != nil
            )
            let delivery = host.state == .ready || host.state == .snapshotted ? "sent" : "queued"
            Trace.line(
                "canvas show \(delivery): \(address.surface) block=\(part) host=\(host.state)"
                    + " detail=\(detail) keepsLive=\(keepsLive) zoom=\(String(format: "%.3f", Double(zoom)))"
            )
            host.send(.show(blockID: part, emphasis: emphasis))
        }
    }

    /// Islands, hidden objects and edges with a hidden end are left out. `nil` when nothing is left.
    static func changedIDs(_ writes: [CanvasWrite], in document: CanvasDocument) -> [String]? {
        var seen = Set<String>()
        let hiddenIDs = Set(document.objects.values.filter(\.hidden).map(\.id))
        let ids = writes.compactMap { write -> String? in
            switch write.op {
            case let .create(object), let .update(object):
                guard object.kind != .island, let current = document[object.id], !current.hidden,
                      !CanvasSummary.touchesHidden(current, hiddenIDs: hiddenIDs),
                      seen.insert(object.id).inserted else { return nil }
                return object.id
            default:
                return nil
            }
        }
        return ids.isEmpty ? nil : ids
    }

    private func pushScene() {
        // A collapsed subtree stays in the document so expand restores the same ids; edges to hidden ends go too.
        let hiddenIDs = Set(document.objects.values.filter(\.hidden).map(\.id))
        let objects = document.objects.values
            // An island-to-island edge is a conversation link, not a diagram edge.
            .filter { $0.kind != .island && !CanvasSummary.isConversationEdge($0, in: document) }
            .filter { !$0.hidden && !CanvasSummary.touchesHidden($0, hiddenIDs: hiddenIDs) }
            .sorted { $0.id < $1.id }
        let rendered = ElementMapping.render(objects)
        recordCanvasShapes(objects)
        let islandObject = document[sketchIslandID]
        let stored = islandObject?.island?.scene

        let json: String?
        if let stored, let merged = Self.mergedSceneJSON(
            stored: stored.elementsJSON,
            rendered: rendered,
            liveObjectIDs: Set(objects.map(\.id))
        ) {
            json = merged
        } else {
            // No stored scene or unparseable bytes: render the document alone, deliberately not an error.
            json = (try? Self.encoder.encode(rendered))
                .flatMap { String(data: $0, encoding: .utf8) }
        }
        guard let json else { return }

        let boardTag = String(boardID.uuidString.prefix(8))
        let islandTag = islandObject?.id ?? "none"
        let bounds = Self.bounds(ofElementsJSON: json)
        let boundsText = bounds.map { "x[\($0.minX)..\($0.maxX)] y[\($0.minY)..\($0.maxY)]" } ?? "none"
        // The viewport travels only on the restore; a non-finite stored viewport is never sent.
        let restoring = pushShouldRestoreViewport
        pushShouldRestoreViewport = false
        let usableStored = (stored?.appState).flatMap { $0.isUsable ? $0 : nil }
        let outboundAppState: IslandScene.AppState? = restoring ? usableStored : nil
        let appStateText = outboundAppState.map { "scroll(\($0.scrollX),\($0.scrollY)) zoom=\($0.zoom)" } ?? "none"
        let elementCount = (try? JSONSerialization.jsonObject(with: Data(json.utf8))).flatMap { $0 as? [Any] }?.count ?? 0
        let queued = islandHost.state != .ready && islandHost.state != .snapshotted
        let frame = islandObject?.frame ?? .zero
        Trace.line(
            "island push: board=\(boardTag) island=\(islandTag) host=\(islandHost.state)"
                + " elements=\(elementCount) bounds=\(boundsText) appState=\(appStateText)"
                + " queued=\(queued) frame=\(Int(frame.width))x\(Int(frame.height))"
                + " restore=\(restoring)"
        )

        islandHost.send(.updateScene(elementsJSON: json, appState: outboundAppState))
    }

    /// Tracing only. `nil` for an empty or unparseable array.
    static func bounds(ofElementsJSON json: String) -> (minX: Double, maxX: Double, minY: Double, maxY: Double)? {
        guard let data = json.data(using: .utf8),
              let array = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
        else { return nil }
        var minX = Double.greatestFiniteMagnitude
        var maxX = -Double.greatestFiniteMagnitude
        var minY = Double.greatestFiniteMagnitude
        var maxY = -Double.greatestFiniteMagnitude
        for element in array {
            guard let x = (element["x"] as? NSNumber)?.doubleValue,
                  let y = (element["y"] as? NSNumber)?.doubleValue
            else { continue }
            let width = (element["width"] as? NSNumber)?.doubleValue ?? 0
            let height = (element["height"] as? NSNumber)?.doubleValue ?? 0
            minX = min(minX, x); maxX = max(maxX, x + width)
            minY = min(minY, y); maxY = max(maxY, y + height)
        }
        guard minX <= maxX, minY <= maxY else { return nil }
        return (minX, maxX, minY, maxY)
    }

    /// Per element: named by a live object → re-rendered; by a deleted object → dropped; by nothing
    /// (decoration) → kept verbatim; rendered but not stored → appended.
    static func mergedSceneJSON(
        stored: String,
        rendered: [ElementMapping.RenderedElement],
        liveObjectIDs: Set<String>
    ) -> String? {
        guard let storedData = stored.data(using: .utf8),
              let storedElements = (try? JSONSerialization.jsonObject(with: storedData)) as? [[String: Any]],
              let renderedData = try? encoder.encode(rendered),
              let renderedElements = (try? JSONSerialization.jsonObject(with: renderedData)) as? [[String: Any]]
        else { return nil }

        var renderedByElementID: [String: [String: Any]] = [:]
        var renderOrder: [String] = []
        for element in renderedElements {
            guard let id = element["id"] as? String else { continue }
            renderedByElementID[id] = element
            renderOrder.append(id)
        }

        var out: [[String: Any]] = []
        var replaced: Set<String> = []
        for element in storedElements {
            let elementID = element["id"] as? String
            let stampedID = (element["customData"] as? [String: Any])?["id"] as? String
            let mintedID = elementID.map { "user-\($0)" }
            let type = element["type"] as? String
            // Mirrors `ElementMapping.lift` rule 4: an unstamped rectangle or ellipse names
            // `user-<id>`; an unstamped arrow names its object only while bindings resolve.
            let objectID: String?
            switch (stampedID, type) {
            case (let stamped?, _):
                objectID = stamped
            case (nil, "rectangle"), (nil, "ellipse"):
                objectID = mintedID
            case (nil, "arrow"):
                objectID = mintedID.flatMap { liveObjectIDs.contains($0) ? $0 : nil }
            default:
                objectID = nil
            }

            guard let objectID else {
                out.append(element) // decoration, verbatim
                continue
            }
            guard liveObjectIDs.contains(objectID) else { continue } // object deleted
            guard let replacement = elementID.flatMap({ renderedByElementID[$0] })
                ?? renderedByElementID[objectID]
            else { continue } // e.g. a label whose object lost its text
            guard let replacementID = replacement["id"] as? String,
                  !replaced.contains(replacementID)
            else { continue }
            out.append(replacement)
            replaced.insert(replacementID)
        }
        for id in renderOrder where !replaced.contains(id) {
            out.append(renderedByElementID[id]!)
        }

        guard JSONSerialization.isValidJSONObject(out),
              let data = try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys])
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - Narration flush

    /// The quiet-window trigger runs on the injected clock without this method.
    @discardableResult
    public func flushNarration(reason: DeltaCoalescer.FlushReason = .turnBoundary) async -> [DeltaCoalescer.Delta] {
        await coalescer.flushNow(reason: reason)
    }

    // MARK: - The write-and-journal seam

    /// The coalescer ingest hops through a task because the `Writer` seam is synchronous.
    private func applyGestureWrite(_ write: CanvasWrite) -> ApplyResult {
        let before = document[write.id]
        let result = applyJournaled(write)
        if case .applied = result, write.author == .user, let after = document[write.id] {
            narration.record(before: before, id: write.id)
            let coalescer = self.coalescer
            Task { await coalescer.ingest(after) }
        }
        return result
    }

    /// The only path that journals a mutation to `document`. Journals the post-apply JSON, so the
    /// revision is the stamped one.
    func applyJournaled(_ write: CanvasWrite) -> ApplyResult {
        let before = document[write.id]
        let result = document.apply(write)
        guard case let .applied(newRevision) = result else { return result }

        let kind: JournalEvent.Kind
        switch write.op {
        case .create, .update:
            guard let after = document[write.id], let json = encoded(after) else { return result }
            let payload = CanvasEventPayload(
                objectID: write.id, objectJSON: json,
                revision: newRevision, author: write.journalAuthor ?? write.author.rawValue
            )
            // An upsert is journaled as a create: that is what happened, and what replay folds correctly.
            kind = before == nil
                ? .canvasObjectCreated(payload)
                : .canvasObjectUpdated(payload)
            if before == nil {
                ProductEvents.capture("canvas_item_created", [
                    "kind": .string(Self.analyticsKind(after.kind)),
                    "author": .string(write.author.rawValue),
                    "board_id": .string(boardID.uuidString),
                ])
            }
        case .delete:
            // Replay reads only `objectID`; the JSON is kept for a human reading the row.
            let payload = CanvasEventPayload(
                objectID: write.id,
                objectJSON: before.flatMap(encoded) ?? "{}",
                revision: newRevision, author: write.journalAuthor ?? write.author.rawValue
            )
            kind = .canvasObjectDeleted(payload)
        }

        let event = JournalEvent(sessionID: sessionID, boardID: boardID, kind: kind)
        appendEvent(event)
        contextMirror.update(objects: Array(document.objects.values), appended: event)
        recordCollaborationChange(write, before: before)
        syncIslands()
        onDocumentChanged?()
        return result
    }

    static func analyticsKind(_ kind: CanvasObject.Kind) -> String {
        switch kind {
        case .node: "node"
        case .edge: "edge"
        case .group: "group"
        case .note: "note"
        case .text: "text"
        case .island: "island"
        case .unknown: "unknown"
        }
    }

    private func recordCollaborationChange(_ write: CanvasWrite, before: CanvasObject?) {
        guard let author = write.journalAuthor.flatMap(BoardContext.Author.init(journalValue:)),
              author == .collaboration else { return }
        let after = document[write.id]
        let movedAfter = after.flatMap { _ in contextMirror.movedAfter(write.id) }
        let labelFor: (String) -> String? = { [document] id in document[id]?.label }
        if let event = ChangeLog.event(before: before, after: after, who: .collaboration, at: Date(),
                                       labelFor: labelFor, movedAfter: movedAfter) {
            contextMirror.record(event)
        }
    }

    nonisolated static func recordUserChanges(_ pairs: [(before: CanvasObject?, after: CanvasObject?)],
                                              labels: [String: String], into mirror: BoardContextMirror,
                                              at date: Date) {
        for pair in pairs {
            let id = pair.after?.id ?? pair.before?.id
            let movedAfter = (pair.before != nil && pair.after != nil) ? id.flatMap(mirror.movedAfter) : nil
            if let event = ChangeLog.event(before: pair.before, after: pair.after, who: .user, at: date,
                                           labelFor: { labels[$0] }, movedAfter: movedAfter) {
                mirror.record(event)
            }
        }
    }

    /// Unjournaled twin of `applyJournaled` for mid-stream document writes; `document`'s setter is file-private.
    @discardableResult
    func applyUnjournaled(_ write: CanvasWrite) -> ApplyResult {
        let result = document.apply(write)
        if case .applied = result {
            contextMirror.update(objects: Array(document.objects.values), appended: nil)
            syncIslands()
            onDocumentChanged?()
        }
        return result
    }

    private func encoded(_ object: CanvasObject) -> String? {
        guard let data = try? Self.encoder.encode(object) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Sorted by id so z-order is stable across syncs.
    private func syncIslands() {
        canvas.islands = document.objects.values
            .filter { $0.kind == .island }
            .sorted { $0.id < $1.id }
        if let presented = canvas.presentedIslandID,
           !canvas.islands.contains(where: { $0.id == presented }) {
            canvas.endPresentation("presented island left the board")
        }
        canvas.conversationEdges = conversationEdges()
        reconcileSelection()
        refreshTaskAreas()
    }

    // MARK: - Selection

    /// A nil `blockID` clears only the same page's anchor: every island posts a collapsed selection
    /// on its first mouseup.
    private func setDocumentSelection(islandID: String, blockID: String?, text: String?) {
        Trace.line("selection: island=\(islandID) block=\(blockID ?? "none")")
        guard let blockID else {
            guard selectedAnchor?.islandID == islandID else { return }
            selectedAnchor = nil
            selectedText = nil
            notifySelectionChanged()
            return
        }
        selectedAnchor = IslandDocument.Anchor(islandID: islandID, block: blockID)
        selectedText = text
        notifySelectionChanged()
    }

    /// For a narrated loop held by a barge-in. Carries no text, so `selectedTextForTurn` reads the block's statements.
    public func select(islandID: String, blockID: String?) {
        setDocumentSelection(islandID: islandID, blockID: blockID, text: nil)
    }

    /// Without this, focus stays on the answered island and every later question amends the same island.
    public func clearSelection(in islandID: String) {
        guard selectedAnchor?.islandID == islandID else { return }
        selectedAnchor = nil
        selectedText = nil
        notifySelectionChanged()
    }

    private func setSketchSelection(_ ids: [String], elementIDs: [String] = []) {
        Trace.line("selection: sketch ids=\(ids.count) elements=\(elementIDs.count)")
        selectedSketchElementIDs = elementIDs
        guard selectedSketchIDs != ids else { return }
        selectedSketchIDs = ids
        contextMirror.sketchSelectionChanged(ids)
        notifySelectionChanged()
    }

    /// One call site per change, so a mirror built on it cannot go stale.
    private func notifySelectionChanged() {
        onSelectionChanged?()
    }

    /// Reconciled against the document because an island can be hidden through several paths.
    private func reconcileSelection() {
        var changed = false
        if let anchor = selectedAnchor {
            let island = document[anchor.islandID]?.island
            if island == nil || island?.minimized == true {
                selectedAnchor = nil
                selectedText = nil
                changed = true
            }
        }
        if whiteboardHasSelection {
            let sketch = document[sketchIslandID]?.island
            if sketch == nil || sketch?.minimized == true {
                selectedSketchIDs = []
                selectedSketchElementIDs = []
                contextMirror.sketchSelectionChanged([])
                changed = true
            }
        }
        if changed { notifySelectionChanged() }
    }
}

// MARK: - IslandElement → MappableElement

extension IslandElement {
    /// A `customData` missing any of the three stamp keys lifts as unstamped. `parent` is optional.
    public var mappable: MappableElement {
        MappableElement(
            id: id, type: type, x: x, y: y, width: width, height: height,
            text: text,
            customData: customData.flatMap { stamp in
                guard let id = stamp["id"], let kind = stamp["kind"], let author = stamp["author"]
                else { return nil }
                return MappableElement.CustomData(id: id, kind: kind, author: author, parent: stamp["parent"],
                                                 role: stamp["role"])
            },
            startBindingElementID: startBindingElementID,
            endBindingElementID: endBindingElementID,
            containerId: containerId,
            points: points
        )
    }
}

// MARK: - NarrationLedger

/// Locked, not coordinator state: the coalescer's sink runs inside the actor, not on the main actor.
private final class NarrationLedger: @unchecked Sendable {
    private let lock = NSLock()
    /// Optional values: "did not exist" (a creation) is a real before-state.
    private var befores: [String: CanvasObject?] = [:]
    private var labels: [String: String] = [:]

    /// First write per batch wins, so five drags narrate as one move from where it started.
    func record(before: CanvasObject?, id: String) {
        lock.lock(); defer { lock.unlock() }
        if befores.index(forKey: id) == nil { befores[id] = before }
    }

    func record(labels new: [String: String]) {
        lock.lock(); defer { lock.unlock() }
        labels.merge(new) { _, newer in newer }
    }

    /// A tombstone becomes a `(before, nil)` pair. The label map survives between batches.
    func drain(for batch: [DeltaCoalescer.Delta]) -> (pairs: [(before: CanvasObject?, after: CanvasObject?)], labels: [String: String]) {
        lock.lock(); defer { lock.unlock() }
        let pairs: [(before: CanvasObject?, after: CanvasObject?)] = batch.map { delta in
            switch delta {
            case let .changed(object):
                (before: befores[object.id] ?? nil, after: Optional(object))
            case let .deleted(tombstone):
                // The tombstone's author decides narration: the person did the erasing, whoever drew it.
                (before: {
                    var before = befores[tombstone.id].flatMap { $0 } ?? tombstone
                    before.author = tombstone.author
                    return before
                }(), after: nil)
            }
        }
        befores.removeAll()
        return (pairs, labels)
    }
}
