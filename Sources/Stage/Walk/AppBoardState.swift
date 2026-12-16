import Foundation
import Base
import KnowledgeBase
import VoiceTurn

// Built fresh per call from memory (context mirror, walk store, open tasks): no network, no model call.

public struct AppBoardStateProvider: BoardStateProvider {

    /// Island in view and its blocks first, then the subject island, then islands nearest the view.
    public static let maxPlaces = 60

    private let boardID: UUID
    private let registry: CanvasCoordinatorRegistry
    private let walks: WalkStore
    private let openTasks: (@Sendable @MainActor (UUID) -> [Decide.BoardState.OpenTask])?
    private let contextProvider: BoardContextProvider?
    private let cache: BoardPlaceCache
    private let sources: any BoardSnapshotSources
    private let folder: (@Sendable @MainActor (UUID) -> String?)?
    private let hasProject: (@Sendable @MainActor (UUID) -> Bool)?
    /// The start SHA of the board's newest change run, for "show me the diff".
    private let changeStart: (@Sendable @MainActor (UUID) -> String?)?
    private let boardTasks: (@Sendable @MainActor (UUID) -> [BoardTask])?
    private let servedState: (@Sendable @MainActor (UUID, SurfaceID, PreviewDescriptor)
        -> Decide.BoardState.ServedIsland?)?
    private let guideTurn: (@Sendable @MainActor (UUID, String, Decide.TurnSource) async -> String?)?
    private let guideActive: (@Sendable @MainActor (UUID) -> Bool)?
    private let guideHoldsSideEffects: (@Sendable @MainActor (UUID) -> Bool)?
    private let guideQuestionOn: (@Sendable @MainActor (UUID) -> Decide.GuideQuestion?)?
    private let agentQuestionOn: (@Sendable @MainActor (UUID) -> Decide.Offer?)?
    private let pullRequestSizes: (any ChangeMapBuilding)?
    private let walkNarrations: (@Sendable (UUID, Address) async -> [String])?
    private let walkRecord: (@Sendable (UUID) async -> ExampleRecord?)?
    private let capabilities: CapabilityFlags

    public init(boardID: UUID, registry: CanvasCoordinatorRegistry, walks: WalkStore,
                 sources: any BoardSnapshotSources,
                 openTasks: (@Sendable @MainActor (UUID) -> [Decide.BoardState.OpenTask])? = nil,
                 cache: BoardPlaceCache = BoardPlaceCache(), contextProvider: BoardContextProvider? = nil,
                 folder: (@Sendable @MainActor (UUID) -> String?)? = nil,
                 hasProject: (@Sendable @MainActor (UUID) -> Bool)? = nil,
                 changeStart: (@Sendable @MainActor (UUID) -> String?)? = nil,
                 boardTasks: (@Sendable @MainActor (UUID) -> [BoardTask])? = nil,
                 servedState: (@Sendable @MainActor (UUID, SurfaceID, PreviewDescriptor)
                     -> Decide.BoardState.ServedIsland?)? = nil,
                 guideTurn: (@Sendable @MainActor (UUID, String, Decide.TurnSource) async -> String?)? = nil,
                 guideActive: (@Sendable @MainActor (UUID) -> Bool)? = nil,
                 guideHoldsSideEffects: (@Sendable @MainActor (UUID) -> Bool)? = nil,
                 guideQuestion: (@Sendable @MainActor (UUID) -> Decide.GuideQuestion?)? = nil,
                 agentQuestion: (@Sendable @MainActor (UUID) -> Decide.Offer?)? = nil,
                 pullRequestSizes: (any ChangeMapBuilding)? = nil,
                 walkNarrations: (@Sendable (UUID, Address) async -> [String])? = nil,
                 walkRecord: (@Sendable (UUID) async -> ExampleRecord?)? = nil,
                 capabilities: CapabilityFlags = .mac) {
        self.capabilities = capabilities
        self.walkNarrations = walkNarrations
        self.walkRecord = walkRecord
        self.guideQuestionOn = guideQuestion
        self.agentQuestionOn = agentQuestion
        self.pullRequestSizes = pullRequestSizes
        self.guideTurn = guideTurn
        self.guideActive = guideActive
        self.guideHoldsSideEffects = guideHoldsSideEffects
        self.boardTasks = boardTasks
        self.servedState = servedState
        self.folder = folder
        self.hasProject = hasProject
        self.changeStart = changeStart
        self.contextProvider = contextProvider
        self.sources = sources
        self.boardID = boardID
        self.registry = registry
        self.walks = walks
        self.openTasks = openTasks
        self.cache = cache
    }

    /// One main-actor hop; islands' blocks come from the cache unless their text changed.
    public func boardState() async -> Decide.BoardState {
        let mirror = registry.contextMirror(for: boardID)
        let objects = mirror?.snapshot().objects ?? []
        let inView = mirror?.islandInViewID
        let subject = mirror?.subjectIslandID
        let (boardID, registry, openTasks) = (self.boardID, self.registry, self.openTasks)
        let readBoardTasks = self.boardTasks
        let readServed = self.servedState
        let readHasProject = self.hasProject
        let previews = objects.compactMap { object -> (SurfaceID, PreviewDescriptor)? in
            guard object.kind == .island, !object.hidden, let preview = object.island?.preview else { return nil }
            return (object.id, preview)
        }
        let (tasks, sketchID, editNotes, editing, notepad, drawing, personTasks, workflow, served, walkFrame, project) = await MainActor.run {
            let coordinator = registry.coordinator(for: boardID)
            // The person's edits to the agent run's brief doc are read first, so a send's brief has them.
            if let coordinator { Self.takeAgentRunDocEdits(board: boardID, in: coordinator) }
            let workflow = (selected: coordinator?.whiteboardHasSelection == true,
                            facts: coordinator?.workflowFacts?(),
                            compiling: coordinator?.workflowCompileID != nil,
                            saved: coordinator?.savedWorkflowNames?() ?? [])
            let notepad = coordinator?.notepadID.flatMap { coordinator?.editableDocument($0)?.markdown }
            let drawing = (coordinator?.drawingPeriod ?? false, coordinator?.personDrawingWords ?? [])
            let served = previews.compactMap { surface, preview -> Decide.BoardState.ServedIsland? in
                readServed?(boardID, surface, preview)
            }
            return (openTasks?(boardID) ?? [], coordinator?.sketchIslandID, coordinator?.personEditNotes ?? [:],
                    coordinator.map(Self.editing(on:)) ?? EditingState(), notepad, drawing,
                    readBoardTasks?(boardID) ?? [], workflow, served, coordinator?.walkFrame,
                    readHasProject?(boardID) ?? true)
        }
        let walkStacks = await walks.snapshot()
        var state = Self.snapshot(objects: objects, islandInView: inView, subjectIsland: subject,
                                  openTasks: tasks, walks: walkStacks, sketchID: sketchID, cache: cache,
                                  reports: sources.reports(board: boardID), sources: sources,
                                  lastDrawn: mirror?.lastWhiteboardLit ?? [])
        Self.addSkillIsland(&state, boardID: boardID, objects: objects)
        // A run idle past the limit is parked first.
        let agentRun = AgentRunStore.shared.sessionParkingIfIdle(board: boardID)
        state.agentRun = agentRun
        state.agentRunWork = await MainActor.run { agentRun.flatMap { AgentRunStore.shared.work(of: $0) } }
        state.brainstorm = BrainstormStore.shared.sessionParkingIfIdle(board: boardID)
        state.decision = DecisionStore.shared.sessionParkingIfIdle(board: boardID)
        Self.addReady(&state, boardID: boardID, objects: objects)
        state.boardTasks = personTasks
        state.hasProjectFolder = project
        state.servedIslands = served
        let record = contextProvider?.record(for: boardID)
        state.previewSelection = record?.facts.previewSelection
        state.topic = record?.conversation.topic
        state.notepad = notepad.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        state.previewProjects = Dictionary(objects.compactMap { object -> (String, String)? in
            guard object.kind == .island, !object.hidden, let preview = object.island?.preview,
                  let root = preview.projectPath, !root.isEmpty else { return nil }
            // The recipe's folder is relative to the run's project root.
            let folder = URL(fileURLWithPath: root).appendingPathComponent(preview.recipe?.cwd ?? "")
                .standardizedFileURL.path
            return (object.id, folder)
        }, uniquingKeysWith: { first, _ in first })
        state.editNotes = editNotes
        state.drawingPeriod = drawing.0
        state.drawingWords = drawing.1
        state.caret = editing.caret
        state.highlight = editing.highlight
        state.highlightText = editing.highlightText
        state.writingFocus = editing.writingFocus
        // Marks an earlier turn already took are not this turn's.
        state.laserSendsImage = registry.laserMarks(for: boardID).map { marks in
            marks.sendsImage
                && !TurnRecords.unclaimed([.laser(screenshot: nil, targets: [], capture: marks.capture)]).isEmpty
        } ?? false
        state.editables = editing.editables
        state.whiteboardSelected = workflow.selected
        state.workflowPending = workflow.facts?.pending ?? false
        state.workflowQuestion = workflow.facts?.question
        state.workflowRunning = workflow.facts?.running ?? false
        state.workflowCompiling = workflow.compiling
        state.savedWorkflowNames = workflow.saved
        var narrations: [String] = []
        if let walkNarrations, let sketchID,
           let paused = walkStacks.walks(for: .localPerson).last(where: { $0.state == .paused && $0.root.surface == sketchID }) {
            narrations = await walkNarrations(boardID, paused.root)
        }
        if let walkNarrations, let sketchID,
           let latest = walkStacks.walks(for: .localPerson).last(where: { $0.root.surface == sketchID }) {
            state.exampleSteps = await walkNarrations(boardID, latest.root)
        }
        if let record = state.packWalk?.record {
            state.exampleRecord = record
            state.exampleSpent = ExampleSpentLedger.shared.spent(record)
        } else if state.packWalk == nil, let walkRecord, sketchID != nil,
           walkStacks.walks(for: .localPerson).contains(where: { $0.root.surface == sketchID }),
           let record = await walkRecord(boardID) {
            state.exampleRecord = record
            state.exampleSpent = ExampleSpentLedger.shared.spent(record)
            // `packWalk.record` carries matching subject ownership; the board-wide record can
            // belong to another idea.
            Trace.line("voice example record board steps=\(record.steps.count) packWalk=\(state.packWalk != nil)")
        }
        state.walkedExamples = Self.walkedExamples(objects: objects)
        state.pausedWalk = await Self.pausedWalk(walkFrame, objects: objects, islandInView: inView,
                                                 sketchID: sketchID, walks: walkStacks, boardID: boardID,
                                                 registry: registry, narrations: narrations,
                                                 record: state.exampleRecord)
        state.capabilities = capabilities
        return state
    }

    /// Each island's walked example record, when a Loop on it has one frame per record step.
    /// Exchange records are left out.
    static func walkedExamples(objects: [CanvasObject]) -> [SurfaceID: ExampleRecord] {
        var held: [SurfaceID: ExampleRecord] = [:]
        for object in objects where object.kind == .island && !object.hidden {
            guard let record = ExchangeRecordStore.shared.walkedRecord(island: object.id),
                  let form = record.primitives, !form.isExchange,
                  let text = object.island?.document?.text else { continue }
            let frames = LoopIsland.loopFrameCounts(in: text)
            guard frames.contains(record.steps.count) else {
                Trace.line("walked example record not used island=\(object.id) steps=\(record.steps.count)"
                           + " loop_frames=\(frames.map(String.init).joined(separator: ",")) reason=walk differs")
                continue
            }
            held[object.id] = record
        }
        return held
    }

    /// How long a paused frame counts as the frame a question is answered on.
    static let endedFrameWindow: TimeInterval = 120

    /// A walk played to its last frame (or last step drawn with its line cut) is finished and gives no frame.
    static func pausedWalk(_ frame: BoardCanvasCoordinator.WalkFrame?, objects: [CanvasObject],
                           islandInView: String?, sketchID: String?, walks: WalkStacks, boardID: UUID,
                           registry: CanvasCoordinatorRegistry, narrations: [String] = [],
                           record: ExampleRecord? = nil, now: Date = Date()) async
        -> Decide.BoardState.PausedWalk? {
        // A paused frame lapses after a window, so later questions are not all answered on it.
        if let frame, frame.ended {
            Trace.line("frame target none island=\(frame.islandID) frame=\(frame.frame + 1) reason=walk finished")
        } else if let frame, now.timeIntervalSince(frame.at) > endedFrameWindow {
            Trace.line("frame target lapsed island=\(frame.islandID) frame=\(frame.frame + 1) reason=window"
                       + " age_s=\(Int(now.timeIntervalSince(frame.at)))")
        } else if let frame,
           let text = objects.first(where: { $0.id == frame.islandID && !$0.hidden })?.island?.document?.text,
           let paused = Decide.BoardState.PausedWalk.loop(island: frame.islandID, statement: frame.statementID,
                                                          frame: frame.frame, ended: frame.ended,
                                                          resumes: frame.resumes, document: text) {
            return paused
        }
        guard let sketchID,
              let latest = walks.walks(for: .localPerson).last(where: { $0.root.surface == sketchID })
        else { return nil }
        guard latest.state == .paused else {
            if latest.state == .finished {
                Trace.line("frame target none island=\(sketchID) step=\(latest.shownThrough.map { $0 + 1 } ?? 0)"
                           + "/\(latest.steps.count) reason=walk finished")
            }
            return nil
        }
        let walk = latest
        let parts = walk.steps.compactMap(\.part)
        let shown = walk.shownThrough
        let current = shown.flatMap { walk.steps.indices.contains($0) ? walk.steps[$0].part : nil }
        // The record's deciding items lead the cue table, so the answer points at them.
        let present = Set(objects.map(\.id))
        let decisive = (record?.decisive?.items ?? []).filter(present.contains)
        let ids = await MainActor.run {
            registry.coordinator(for: boardID)?.drawingIDs(around: parts) ?? Set(parts)
        }.union(decisive)
        let table = CueTable.whiteboard(sketchID, objects: objects.filter { ids.contains($0.id) },
                                        lit: decisive + (current.map { [$0] } ?? []))
        guard !table.isEmpty else { return nil }
        // The last step the board shows (drawn, even when its line was cut).
        let step = shown ?? -1
        let matches = record.map { $0.steps.count == walk.steps.count } ?? false
        let title = matches && step >= 0 ? record?.title(ofStep: step + 1) : nil
        var lines = [
            step >= 0
                ? "The walk of the drawing on the whiteboard is paused after "
                    + (title.map { "the step titled \"\($0)\"" } ?? "step \(step + 1) of \(walk.steps.count)") + "."
                : "The walk of the drawing on the whiteboard is paused before its first step.",
        ]
        if let record {
            lines += record.frameAnswerLines(shownThrough: matches ? step + 1 : record.steps.count,
                                             spent: ExampleSpentLedger.shared.spent(record))
        } else {
            lines += Self.walkStepLines(narrations, pausedAfter: step)
        }
        Trace.line("frame answer steps whiteboard root=\(walk.root.optionKey) paused_after=\(step + 1)"
                   + " narrations=\(narrations.count) to_come=\(max(0, narrations.count - (step + 1)))")
        Trace.line("frame answer record " + (record.map { record in
            "step=\(step + 1) title=\"\(title ?? "")\" decisive=\(decisive.joined(separator: ","))"
                + " reason=\(record.reason == nil ? "no" : "yes")"
                + " decisive_step=\(record.decisive.flatMap { record.title(ofStep: $0.step) }.map { "\"\($0)\"" } ?? "none")"
        } ?? "none step=\(step + 1)"))
        lines += [
            "Answer the question from the drawing as it is now, in one or two sentences. Point at the elements you"
                + " talk about with the markers below.",
            Decide.BoardState.PausedWalk.whyRule,
            CueTable.labelRule,
            // The walk never goes on by itself; Bicycle's question ends the reply.
            "The walk stays paused after your answer. Do not ask about it in your own words.",
        ]
        let block = lines.joined(separator: "\n")
        return .init(surface: .whiteboard, island: sketchID, root: walk.root, frame: max(0, step),
                     frameCount: walk.steps.count, ended: false, resumes: true, cues: table, promptBlock: block)
    }

    static func walkStepLines(_ narrations: [String], pausedAfter step: Int) -> [String] {
        let said = narrations.enumerated().filter { !$0.element.isEmpty }
        guard !said.isEmpty else { return [] }
        let done = said.filter { $0.offset <= step }.map { "Step \($0.offset + 1): \($0.element)" }
        let next = said.filter { $0.offset > step }.map { "Step \($0.offset + 1): \($0.element)" }
        var lines: [String] = []
        if !done.isEmpty { lines.append("Steps already shown:\n" + done.joined(separator: "\n")) }
        if !next.isEmpty { lines.append("Steps still to come (not shown yet):\n" + next.joined(separator: "\n")) }
        return lines
    }

    // MARK: - A look at code

    public func guideLine(for words: String, source: Decide.TurnSource) async -> String? {
        guard let guideTurn else { return nil }
        let boardID = boardID
        return await guideTurn(boardID, words, source)
    }

    public func guideTourActive() async -> Bool {
        guard let guideActive else { return false }
        let boardID = boardID
        return await MainActor.run { guideActive(boardID) }
    }

    public func guideTourHoldsSideEffects() async -> Bool {
        guard let guideHoldsSideEffects else { return false }
        let boardID = boardID
        return await MainActor.run { guideHoldsSideEffects(boardID) }
    }

    public func guideQuestion() async -> Decide.GuideQuestion? {
        guard let guideQuestionOn else { return nil }
        let boardID = boardID
        return await MainActor.run { guideQuestionOn(boardID) }
    }

    public func agentQuestion() async -> Decide.Offer? {
        guard let agentQuestionOn else { return nil }
        let boardID = boardID
        return await MainActor.run { agentQuestionOn(boardID) }
    }

    // MARK: - A pull request

    /// `PullRequestRef` only finds the reference; Jev decides what to do with it.
    public func pullRequest(words: String, history: [String], waitingAtMost: Duration) async
        -> Decide.BoardState.PullRequestInPlay? {
        let pastedLinks = registry.pastedItems(for: boardID).filter { $0.kind == .link }.reversed().map(\.text)
        let earlier = history.reversed()
        var found: Decide.BoardState.PullRequestInPlay?
        if let ref = PullRequestRef.first(in: words) {
            found = .init(ref: ref, source: .turn)
        } else if let number = PullRequestRef.bareNumber(in: words) {
            let named = (pastedLinks + earlier).lazy.compactMap { PullRequestRef.first(in: $0) }.first
            if let named {
                found = .init(ref: named.numbered(number), source: .number)
            } else if let remote = await folderRemote() {
                found = PullRequestRef.on(remote: remote, number: number).map { .init(ref: $0, source: .number) }
            }
        } else if let local = PresentationSkillRegistry.shared.localChange(board: boardID) {
            found = .init(ref: local, source: .paste)
        } else if let ref = pastedLinks.lazy.compactMap({ PullRequestRef.first(in: $0) }).first {
            found = .init(ref: ref, source: .paste)
        } else if let ref = AgentRunStore.shared.session(board: boardID)?.back?.facts.pullRequest {
            found = .init(ref: ref, source: .run)
        } else if let ref = earlier.lazy.compactMap({ PullRequestRef.first(in: $0) }).first {
            found = .init(ref: ref, source: .conversation)
        } else if let material = PullRequestMaterialStore.shared.entry(board: boardID) {
            // The board's pasted pull request stays in play while its material is held, even with no link in recent words.
            found = .init(ref: material.pr, source: .paste)
        }
        guard var found else { return nil }
        let started = ContinuousClock.now
        found.size = await pullRequestSizes?.pullRequestSize(found.ref, waitingAtMost: waitingAtMost)
        let waited = ContinuousClock.now - started
        let name = found.ref.shortName.lowercased()
        found.mapOnBoard = registry.contextMirror(for: boardID)?.snapshot().objects.first { object in
            object.kind == .island && !object.hidden && Decide.ChangeMapAction.isChangeMap(object.id)
                && (object.label ?? "").lowercased().contains(name)
        }?.id
        if let material = PullRequestMaterialStore.shared.entry(board: boardID), material.pr == found.ref {
            found.mapStage = material.mapStage
        }
        Trace.line("pull request in play pr=\(found.ref.shortName) source=\(found.source.rawValue) "
                   + "size=\(found.size?.described ?? "unknown") waited_ms=\(Self.milliseconds(waited)) "
                   + "map_on_board=\(found.mapOnBoard != nil) map_stage=\(found.mapStage)")
        return found
    }

    static func milliseconds(_ duration: Duration) -> Int {
        Int(duration.components.seconds) * 1000 + Int(duration.components.attoseconds / 1_000_000_000_000_000)
    }

    private func folderRemote() async -> String? {
        let boardID = self.boardID
        guard let folder, let cwd = await MainActor.run(body: { folder(boardID) }), !cwd.isEmpty else { return nil }
        return await Task.detached {
            ProjectDocuments.git(["remote", "get-url", "origin"], root: URL(fileURLWithPath: cwd))?
                .first.map { PullRequestRef.normalizedRemote($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }.value
    }

    public func codeLook(for text: String) async -> Decide.CodeLook? {
        guard Decide.CodeLook.asksToLookAtCode(text) else { return nil }
        let boardID = self.boardID
        guard let folder, let cwd = await MainActor.run(body: { folder(boardID) }), !cwd.isEmpty else { return nil }
        // Spoken words name a file only with "code" or a file name, so "show me the flow diagram" is left to the board.
        let byWords = Decide.CodeLook.namesCode(text) || !Decide.CodeLook.fileTokens(text).isEmpty
        let named = byWords
        let resolved: String? = named
            ? await Task.detached { ProjectFileLookup.resolve(text, repoPath: cwd, byWords: byWords) }.value
            : nil
        if let resolved {
            Trace.line("code look file=\(resolved)")
            return .file(resolved)
        }
        guard Decide.CodeLook.asksForChanges(text) else { return nil }
        let islands = registry.contextMirror(for: boardID)?.snapshot().objects
            .filter { $0.kind == .island && !$0.hidden } ?? []
        if Self.holdsDiffBlock(islands) {
            Trace.line("code look changes: a Diff block is on the board, left to the board")
            return nil
        }
        // The newest change run's commits count as changes.
        let changeStart = self.changeStart
        let start = await MainActor.run(body: { changeStart?(boardID) })
        let (uncommitted, commits) = await Task.detached {
            (ProjectFileLookup.hasUncommittedChanges(repoPath: cwd),
             start.map { ProjectFileLookup.commitCount(repoPath: cwd, since: $0) } ?? 0)
        }.value
        let changed = uncommitted || commits > 0
        Trace.line("code look changes folder=\(cwd) changed=\(changed) uncommitted=\(uncommitted) run_commits=\(commits)")
        return changed ? .changes(folder: URL(fileURLWithPath: cwd).standardizedFileURL.path) : nil
    }

    /// Only files inside the board's folder count, since px0 serves that folder.
    public func subjectCode(previewFolders: [SurfaceID: String], retrieved: [String]) async -> Decide.SubjectCode? {
        let boardID = self.boardID
        guard let folder, let cwd = await MainActor.run(body: { folder(boardID) }), !cwd.isEmpty else { return nil }
        let root = URL(fileURLWithPath: cwd).standardizedFileURL.path
        let inside: @Sendable (String) -> Bool = { $0 == root || $0.hasPrefix(root + "/") }
        return await Task.detached {
            var previews: [SurfaceID: String] = [:]
            for (surface, projectFolder) in previewFolders where inside(projectFolder) {
                if let file = ProjectFileLookup.entryFile(in: projectFolder, repoPath: root) { previews[surface] = file }
            }
            let files = retrieved.compactMap { relative -> String? in
                let path = relative.hasPrefix("/") ? relative
                    : URL(fileURLWithPath: root).appendingPathComponent(relative).standardizedFileURL.path
                var isDirectory: ObjCBool = false
                guard inside(path), FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
                      !isDirectory.boolValue else { return nil }
                return path
            }
            Trace.line("code look by subject previews=\(previews.count) retrieved=\(files.count)")
            return Decide.SubjectCode(previewFiles: previews, retrieved: files)
        }.value
    }

    static func holdsDiffBlock(_ islands: [CanvasObject]) -> Bool {
        islands.contains { island in
            guard let text = island.island?.document?.text else { return false }
            return text.split(separator: "\n").contains { callee(of: String($0)) == "Diff" }
        }
    }

    // MARK: - Editable documents

    struct EditingState: Sendable {
        var caret: Address?
        var highlight: Address?
        var highlightText: String?
        var writingFocus: SurfaceID?
        var editables: [Decide.BoardState.EditableSurface] = []
    }

    @MainActor
    static func takeAgentRunDocEdits(board: UUID, in coordinator: BoardCanvasCoordinator) {
        guard let run = AgentRunStore.shared.session(board: board), run.isPreparing, !run.docSent,
              let docID = run.docID, let markdown = coordinator.editableMarkdown(docID) else { return }
        var kept = run.personSections.count
        let updated = AgentRunStore.shared.update(board: board, only: run.id) { kept = $0.takeDocEdits(markdown) }
        guard let updated, updated.personSections != run.personSections else { return }
        Trace.line("agent run brief doc id=\(docID) board=\(board.uuidString.prefix(8)) outcome=kept_person=\(kept)"
                   + " read=before-turn")
    }

    @MainActor
    static func editing(on coordinator: BoardCanvasCoordinator) -> EditingState {
        let focus = coordinator.writingFocus
        let ids = coordinator.document.objects.values
            .filter { $0.kind == .island && !$0.hidden && $0.island?.minimized == false && $0.island?.editable != nil }
            .map(\.id)
            .sorted { a, b in (a == focus) != (b == focus) ? a == focus : a < b }
        let editables = ids.compactMap { id -> Decide.BoardState.EditableSurface? in
            guard let doc = coordinator.editableDocument(id) else { return nil }
            return Decide.BoardState.EditableSurface(
                surface: id, kindID: doc.kindID, title: doc.title, blocks: doc.partOptions,
                lastEdited: doc.lastEditedBlockID,
                sendable: DocumentKinds.shipped.kind(doc.kindID)?.send != nil,
                sent: doc.sent != nil, changedSinceSent: doc.changedSinceSent,
                imageBlocks: doc.blocks.filter { $0.kind == .image }.map(\.id),
                request: doc.sent?.taskID ?? doc.dispatchOrigin?.request)
        }
        return EditingState(caret: coordinator.editableCaret, highlight: coordinator.editableHighlight?.address,
                            highlightText: coordinator.editableHighlight?.text, writingFocus: focus,
                            editables: editables)
    }

    /// `caret` and editable documents are filled by `boardState()`; `pendingOffer` by the turn router.
    public static func snapshot(objects: [CanvasObject], islandInView: String?, subjectIsland: String?,
                                 openTasks: [Decide.BoardState.OpenTask], walks: WalkStacks,
                                 sketchID: String? = nil, cache: BoardPlaceCache = BoardPlaceCache(),
                                 reports: [Decide.Report] = [], sources: any BoardSnapshotSources,
                                 lastDrawn: [String] = [])
        -> Decide.BoardState {
        let islands = objects.filter { $0.kind == .island && !$0.hidden }
        let byID = Dictionary(islands.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let sketchID = sketchID
            ?? islands.first { $0.island?.islandType == NativeIslandCatalog.excalidraw.type }?.id
        let inView = islandInView.flatMap { byID[$0] }
        let subject = subjectIsland.flatMap { byID[$0] }

        let centre = inView.map { BoardPoint(x: $0.frame.midX, y: $0.frame.midY) }
        let rest = islands.filter { $0.id != inView?.id && $0.id != subject?.id }.sorted { a, b in
            guard let centre else { return a.id < b.id }
            let da = hypot(a.frame.midX - centre.x, a.frame.midY - centre.y)
            let db = hypot(b.frame.midX - centre.x, b.frame.midY - centre.y)
            return da == db ? a.id < b.id : da < db
        }
        var places: [Decide.BoardState.Place] = []
        var keys = Set<String>()
        // A diagram, table or list is listed past the cap too, so Jev can name it on any island.
        func add(_ place: Decide.BoardState.Place, always: Bool = false) {
            guard always || places.count < maxPlaces, keys.insert(place.key).inserted else { return }
            places.append(place)
        }
        var subjectBlocks: [Address] = []
        var latestDrawing: Address?
        var parts: [Decide.BoardState.Place] = []
        var followUps: [String: [String]] = [:]
        var flowWalks: [SurfaceID: [Address]] = [:]
        let objectsByID = Dictionary(objects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for island in [inView, subject].compactMap({ $0 }) + rest {
            let root = Address(surface: island.id)
            if island.id == sketchID {
                add(.init(key: root.optionKey, address: root, label: "the whiteboard", kind: .island))
                let rows = CueTable.whiteboard(island.id, objects: objects).rows
                let groups = Set(rows.compactMap { row in
                    row.address.part.flatMap { objectsByID[$0]?.kind == .group ? $0 : nil }
                })
                for row in rows {
                    let parent = row.address.part.flatMap { objectsByID[$0]?.parentID }
                        .flatMap { groups.contains($0) ? Address(surface: island.id, part: $0) : nil }
                    add(.init(key: row.address.optionKey, address: row.address, label: row.label,
                              kind: .whiteboardElement, parent: parent))
                }
                // Each drawing is its own place, addressed by its first box in arrow order.
                let drawings = WhiteboardDrawings.all(objects)
                // The latest holds what Canvas drew last; with no record, the last in reading order.
                let latest = drawings.first { drawing in lastDrawn.contains { drawing.ids.contains($0) } }
                    ?? drawings.last
                for (index, drawing) in drawings.enumerated() {
                    guard let anchor = drawing.anchor else { continue }
                    let address = Address(surface: island.id, part: anchor)
                    if drawing == latest { latestDrawing = address }
                    add(.init(key: Decide.BoardState.Place.drawingKey(index + 1), address: address,
                              label: drawingLabel(drawing, number: index + 1, latest: drawing == latest),
                              kind: .whiteboardElement, structure: .diagram), always: true)
                }
                continue
            }
            add(.init(key: root.optionKey, address: root, label: islandLabel(island), kind: .island,
                      takesAnswer: island.island?.document?.takesAnswer ?? false))
            guard let text = island.island?.document?.text else { continue }
            let questions = sources.followUpQuestions(in: text)
            if !questions.isEmpty { followUps[island.id] = questions }
            let entry = cache.entry(island.id, text: text)
            for block in entry.blocks { add(block, always: entry.structures.contains(block.key)) }
            parts += entry.parts
            if island.id == subject?.id { subjectBlocks = entry.steps }
            if !entry.flow.isEmpty { flowWalks[island.id] = entry.flow }
        }
        var state = Decide.BoardState(islandInView: inView?.id, subjectIsland: subject?.id,
                                      subjectBlocks: subjectBlocks, places: places, openTasks: openTasks,
                                      walks: walks, pendingOffer: nil)
        state.parts = parts
        state.visualSurfaces = visualSurfaces(islands, sketchID: sketchID, objects: objects)
        state.followUps = followUps
        state.flowWalks = flowWalks
        state.latestDrawing = latestDrawing
        let resolved = state
        state.reports = sources.reportEntries(reports) {
            reportAddress($0, objects: objects, sketchID: sketchID, board: resolved)
        }
        return state
    }

    /// A figure, chart or image makes an island a visual answer.
    static let visualCallees: Set<String> = [
        "Flow", "Sequence", "Loop", "Variants", "World", "Image", "ImageBlock", "ImageGallery", "Video",
    ]

    /// A preview, file or note is never a visual answer.
    static func visualSurfaces(_ islands: [CanvasObject], sketchID: String?,
                               objects: [CanvasObject]) -> Set<String> {
        var found = Set<String>()
        for island in islands {
            if Decide.ChangeMapAction.isChangeMap(island.id) { found.insert(island.id); continue }
            if island.id == sketchID {
                if !WhiteboardDrawings.all(objects).isEmpty { found.insert(island.id) }
                continue
            }
            guard island.island?.preview == nil, island.island?.editable == nil,
                  let document = island.island?.document, case .authored = document.source else { continue }
            let visual = document.text.split(separator: "\n").contains { line in
                let name = callee(of: String(line))
                return visualCallees.contains(name) || name.hasSuffix("Chart")
            }
            if visual { found.insert(island.id) }
        }
        return found
    }

    /// Title and box labels as context, so "it" can be matched to the drawing.
    static func drawingLabel(_ drawing: BoardDrawing, number: Int, latest: Bool) -> String {
        var label = "Drawing \(number) on the whiteboard" + (latest ? ", drawn last" : "") + ": " + drawing.title
        let shown = drawing.labels.prefix(maxDrawingLabels)
        if !shown.isEmpty {
            label += ". Boxes: " + shown.joined(separator: ", ")
            let more = drawing.labels.count - shown.count
            if more > 0 { label += ", and \(more) more" }
        }
        return label
    }

    static let maxDrawingLabels = 12

    // MARK: - Report addresses

    /// A bare whiteboard element id becomes that element; a file shows on a Diff block naming it, else the view stays.
    static func reportAddress(_ address: Address, objects: [CanvasObject], sketchID: String?,
                              board: Decide.BoardState) -> (address: Address, shown: Address?, name: String) {
        let visible = objects.filter { !$0.hidden }
        if let path = address.filePath {
            return (address, diffBlock(showing: path, islands: visible.filter { $0.kind == .island }), path)
        }
        if let url = address.url { return (address, nil, url) }
        let byID = Dictionary(visible.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if address.part == nil, let sketchID, let object = byID[address.surface], object.kind != .island {
            let element = Address(surface: sketchID, part: object.id)
            let label = (object.label ?? object.edge?.edgeLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return (element, element, label.isEmpty ? "an element on the whiteboard" : label)
        }
        if byID[address.surface]?.kind == .island || address.surface == sketchID {
            return (address, address, board.place(at: address)?.label ?? "a part of the board")
        }
        return (address, nil, address.part ?? address.surface)
    }

    static func diffBlock(showing path: String, islands: [CanvasObject]) -> Address? {
        let wanted = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty else { return nil }
        for island in islands {
            guard let text = island.island?.document?.text else { continue }
            for raw in text.split(separator: "\n") {
                let line = String(raw)
                guard callee(of: line) == "Diff", let id = OpenUILang.statementID(of: line),
                      let equals = line.firstIndex(of: "="),
                      let file = CueTable.stringLiterals(in: String(line[equals...])).first?
                          .trimmingCharacters(in: .whitespacesAndNewlines), !file.isEmpty else { continue }
                if file == wanted || file.hasSuffix("/" + wanted) || wanted.hasSuffix("/" + file) {
                    return Address(surface: island.id, part: id)
                }
            }
        }
        return nil
    }

    public static func openTasks(_ tasks: [WorkTask], runs: [WorkRun], boardID: UUID,
                                 islandsOnBoard: Set<String>,
                                 taskLabels: [UUID: String] = [:]) -> [Decide.BoardState.OpenTask] {
        let runsByID = Dictionary(runs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return tasks.filter { $0.isOpen && $0.scope.boardID == boardID }.map { task in
            let anchors = task.runs.compactMap { runsByID[$0] }
                .map { WorkRun.workingIslandID(for: $0) }
                .filter { islandsOnBoard.contains($0) }
                .map { Address(surface: $0) }
            return .init(id: task.id, key: "task-" + task.id.uuidString.lowercased().prefix(8),
                         brief: task.brief, anchors: anchors,
                         taskLabel: task.boardTaskID.flatMap { taskLabels[$0] })
        }
    }

    static func places(_ islandID: String, document text: String) -> BoardPlaceCache.Entry {
        let structures = structureBlocks(islandID, document: text)
        let spoken = Dictionary(structures.map { ($0.place.key, $0.place) }, uniquingKeysWith: { first, _ in first })
        // Statements inside a diagram are its parts; inside a table or list they are blocks under the structure.
        let lines = statementLines(text)
        var insideDiagram = Set<String>()
        var parentOf: [String: Address] = [:]
        for (structure, place) in structures {
            guard let id = place.address.part else { continue }
            let inside = descendants(of: id, lines: lines)
            if structure == .diagram {
                insideDiagram.formUnion(inside)
            } else {
                for child in inside where parentOf[child] == nil { parentOf[child] = place.address }
            }
        }
        var blocks = CueTable.island(islandID, document: text).rows.filter {
            guard let part = $0.address.part else { return false }
            return !insideDiagram.contains(part)
        }.map { row -> Decide.BoardState.Place in
            if let place = spoken[row.address.optionKey] { return place }
            return Decide.BoardState.Place(
                key: row.address.optionKey, address: row.address, label: blockLabel(row.label),
                kind: blockKind(row.label), parent: row.address.part.flatMap { parentOf[$0] })
        }
        // The cue table stops at `CueTable.maxRows`; a structure past it is still a place.
        let listed = Set(blocks.map(\.key))
        blocks += structures.map(\.place).filter { !listed.contains($0.key) }
        return BoardPlaceCache.Entry(blocks: blocks, steps: walkSteps(islandID, document: text),
                                     structures: Set(spoken.keys),
                                     parts: structureParts(structures, lines: lines, document: text),
                                     flow: flowOrder(islandID, document: text))
    }

    // MARK: - A flowchart's boxes in arrow order

    /// The first flowchart's boxes in arrow order; ties in document order, cycles broken at the
    /// first box.
    static func flowOrder(_ islandID: String, document text: String) -> [Address] {
        let lines = statementLines(text)
        let order = OpenUILang.readingOrder(text)
        func literals(_ id: String) -> [String] {
            guard let line = lines[id], let equals = line.firstIndex(of: "=") else { return [] }
            return CueTable.stringLiterals(in: String(line[equals...]))
        }
        for figure in order where callee(of: lines[figure] ?? "") == "Flow" {
            let inside = descendants(of: figure, lines: lines)
            let nodes = order.filter {
                inside.contains($0) && callee(of: lines[$0] ?? "") == "FlowNode" && CueTable.isOfferableKey($0)
            }
            guard nodes.count >= 2 else { continue }
            var statementOf: [String: String] = [:]
            for node in nodes {
                if let id = literals(node).first, statementOf[id] == nil { statementOf[id] = node }
            }
            var outgoing: [String: [String]] = [:]
            var incoming: [String: Int] = [:]
            for edge in order where inside.contains(edge) && callee(of: lines[edge] ?? "") == "FlowEdge" {
                let ends = literals(edge)
                guard ends.count >= 2, let from = statementOf[ends[0]], let to = statementOf[ends[1]], from != to,
                      outgoing[from]?.contains(to) != true else { continue }
                outgoing[from, default: []].append(to)
                incoming[to, default: 0] += 1
            }
            guard !outgoing.isEmpty else { continue }
            var walked: [String] = []
            var left = nodes
            while !left.isEmpty {
                let next = left.first { (incoming[$0] ?? 0) == 0 } ?? left[0]
                left.removeAll { $0 == next }
                walked.append(next)
                for to in outgoing[next] ?? [] { incoming[to, default: 0] -= 1 }
            }
            return walked.map { Address(surface: islandID, part: $0) }
        }
        return []
    }

    // MARK: - Parts of a structure

    static func statementLines(_ text: String) -> [String: String] {
        var lines: [String: String] = [:]
        for raw in text.split(separator: "\n") {
            let line = String(raw)
            if let id = OpenUILang.statementID(of: line), lines[id] == nil { lines[id] = line }
        }
        return lines
    }

    static func descendants(of id: String, lines: [String: String]) -> Set<String> {
        var found = Set<String>()
        var queue = [id]
        while let next = queue.popLast() {
            guard let line = lines[next] else { continue }
            for child in OpenUILang.referencedIDs(in: line) where child != id && lines[child] != nil
                && found.insert(child).inserted {
                queue.append(child)
            }
        }
        return found
    }

    static func callee(of line: String) -> String {
        guard let equals = line.firstIndex(of: "=") else { return "" }
        return String(line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            .prefix { $0.isLetter || $0.isNumber })
    }

    /// Part addresses: a node's statement id, `<table>:r<n>`, `<list>:i<n>` (1-based).
    static func structureParts(_ structures: [(structure: Structure, place: Decide.BoardState.Place)],
                               lines: [String: String], document text: String) -> [Decide.BoardState.Place] {
        let order = OpenUILang.readingOrder(text)
        var parts: [Decide.BoardState.Place] = []
        for (structure, block) in structures {
            guard let id = block.address.part, let line = lines[id] else { continue }
            let surface = block.address.surface
            func part(_ partID: String, _ label: String) {
                let address = Address(surface: surface, part: partID)
                parts.append(.init(key: address.optionKey, address: address, label: label + ", in " + block.label,
                                   kind: .block, parent: block.address))
            }
            switch structure {
            case .diagram:
                let inside = descendants(of: id, lines: lines)
                for node in order where inside.contains(node) && CueTable.isOfferableKey(node) {
                    guard let nodeLine = lines[node] else { continue }
                    let name = callee(of: nodeLine)
                    guard name.hasSuffix("Node") || name.hasSuffix("Participant") else { continue }
                    let literals = CueTable.stringLiterals(in: String(nodeLine[nodeLine.firstIndex(of: "=")!...]))
                    let title = literals.count > 1 && !literals[1].isEmpty ? literals[1] : (literals.first ?? node)
                    part(node, "the \(CueTable.cut(title)) node")
                }
            case .table:
                let inside = descendants(of: id, lines: lines)
                let colLine: String? = line.contains("Col(") ? line
                    : order.first { inside.contains($0) && lines[$0].map { callee(of: $0) == "Col" } == true }
                        .flatMap { lines[$0] }
                guard let colLine, let start = colLine.range(of: "Col(") else { continue }
                var column = String(colLine[start.upperBound...])
                if let next = column.range(of: "Col(") { column = String(column[..<next.lowerBound]) }
                let values = CueTable.stringLiterals(in: column).dropFirst()
                for (index, value) in values.enumerated() {
                    part("\(id):r\(index + 1)", "row \(index + 1) '\(CueTable.cut(value))'")
                }
            case .list:
                var items = order.filter { OpenUILang.referencedIDs(in: line).contains($0) && $0 != id }
                if items.count == 1, let only = lines[items[0]], callee(of: only).isEmpty {
                    let entries = OpenUILang.referencedIDs(in: only)
                    items = order.filter { entries.contains($0) }
                }
                for (index, item) in items.enumerated() {
                    let itemLine = lines[item] ?? ""
                    let title = itemLine.firstIndex(of: "=").flatMap {
                        CueTable.stringLiterals(in: String(itemLine[$0...])).first { !$0.isEmpty }
                    } ?? item
                    part("\(id):i\(index + 1)", "item \(index + 1) '\(CueTable.cut(title))'")
                }
            }
        }
        return parts
    }

    // MARK: - Diagrams, tables and lists

    public typealias Structure = Decide.BoardState.Structure

    static let structureCallees: [String: (structure: Structure, noun: String)] = [
        "Flow": (.diagram, "flow diagram"), "Sequence": (.diagram, "sequence diagram"),
        "Table": (.table, "table"),
        "ListBlock": (.list, "list"), "List": (.list, "list"), "Steps": (.list, "steps list"),
        "Timeline": (.list, "timeline"),
    ]

    public static func structureBlocks(_ islandID: String, document text: String)
        -> [(structure: Structure, place: Decide.BoardState.Place)] {
        var lines: [String: String] = [:]
        for raw in text.split(separator: "\n") {
            let line = String(raw)
            if let id = OpenUILang.statementID(of: line), lines[id] == nil { lines[id] = line }
        }
        return OpenUILang.readingOrder(text).compactMap { id in
            guard id != "root", CueTable.isOfferableKey(id), let line = lines[id],
                  let equals = line.firstIndex(of: "=") else { return nil }
            let callee = String(line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
                .prefix { $0.isLetter || $0.isNumber })
            guard let (structure, noun) = structureCallees[callee] else { return nil }
            let address = Address(surface: islandID, part: id)
            let cueLabel = CueTable.label(ofStatement: line)
            let title = cueLabel.dropFirst(callee.count).trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            return (structure, .init(key: address.optionKey, address: address,
                                     label: spokenLabel(noun: noun, title: title), kind: .block,
                                     structure: structure))
        }
    }

    static func spokenLabel(noun: String, title: String) -> String {
        guard !title.isEmpty else { return "the \(noun)" }
        let words = title.split(separator: " ")
        if words.count <= 3, !noun.contains(" "), !title.contains(where: { ",:;".contains($0) }) {
            return "the \(title.lowercased()) \(noun)"
        }
        return "the \(noun) '\(title)'"
    }

    public static func structureNamed(in words: String) -> Structure? {
        Structure.named(in: words)
    }

    // MARK: - Labels

    private static func islandLabel(_ island: CanvasObject) -> String {
        if let editable = island.island?.editable {
            let kind = DocumentKinds.shipped.kind(editable.kindID)?.displayName ?? editable.kindID
            return "\(kind): \(editable.title)"
        }
        let label = (island.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return label.isEmpty ? "island" : label
    }

    static let componentNouns: [String: String] = [
        "Flow": "diagram", "Sequence": "diagram", "Table": "table", "WorldChart": "chart",
        "Video": "video", "Steps": "steps", "Diff": "diff",
    ]

    static func blockLabel(_ cueLabel: String) -> String {
        let callee = String(cueLabel.prefix { $0.isLetter || $0.isNumber })
        guard let noun = componentNouns[callee] else { return cueLabel }
        return callee + " " + noun + cueLabel.dropFirst(callee.count)
    }

    static func blockKind(_ cueLabel: String) -> Decide.BoardState.Place.Kind {
        let callee = String(cueLabel.prefix { $0.isLetter || $0.isNumber })
        return callee.hasSuffix("Input") || callee.hasSuffix("Button") || callee == "Buttons" ? .control : .block
    }

    /// Root's blocks in order without its header; a list of sections opens into its sections.
    static func walkSteps(_ islandID: String, document: String) -> [Address] {
        var lines: [String: String] = [:]
        for raw in document.split(separator: "\n") {
            let line = String(raw)
            if let id = OpenUILang.statementID(of: line), lines[id] == nil { lines[id] = line }
        }
        func callee(_ id: String) -> String {
            guard let line = lines[id], let equals = line.firstIndex(of: "=") else { return "" }
            return String(line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
                .prefix { $0.isLetter || $0.isNumber })
        }
        let order = OpenUILang.readingOrder(document)
        func children(_ id: String) -> [String] {
            guard let line = lines[id] else { return [] }
            let named = OpenUILang.referencedIDs(in: line)
            return order.filter { named.contains($0) && $0 != id }
        }
        let lists: Set<String> = ["SectionBlock", "Accordion", "Tabs", "Steps"]
        var steps: [String] = []
        for id in children("root") where callee(id) != "CardHeader" {
            let opened = lists.contains(callee(id)) ? children(id) : [id]
            for step in opened where !steps.contains(step) && CueTable.isOfferableKey(step)
                && !step.hasSuffix("Asked") { steps.append(step) }
        }
        return steps.map { Address(surface: islandID, part: $0) }
    }
}

/// Each island's places, reparsed only when its document text changes. One per board.
public final class BoardPlaceCache: @unchecked Sendable {
    public struct Entry: Sendable {
        let blocks: [Decide.BoardState.Place]
        let steps: [Address]
        var structures: Set<String> = []
        var parts: [Decide.BoardState.Place] = []
        var flow: [Address] = []
    }

    private let lock = Lock()
    private var entries: [String: (text: String, entry: Entry)] = [:]

    public init() {}

    func entry(_ islandID: String, text: String) -> Entry {
        if let hit = lock.withLock({ entries[islandID] }), hit.text == text { return hit.entry }
        let entry = AppBoardStateProvider.places(islandID, document: text)
        lock.withLock { entries[islandID] = (text, entry) }
        return entry
    }
}
