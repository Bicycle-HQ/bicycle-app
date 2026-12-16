import Foundation
import Base

// A task with an island gets a labelled area around its islands. The × closes the task; its islands
// stay, untasked, and its agents keep running.

public struct TaskRunState: Sendable, Equatable {
    public var running: Bool
    public var needsYou: Bool
    /// Shown on a finished task, so a failed, timed-out or cancelled run never reads "done".
    public var ended: TurnLedger.State?

    public init(running: Bool = false, needsYou: Bool = false, ended: TurnLedger.State? = nil) {
        self.running = running
        self.needsYou = needsYou
        self.ended = ended
    }
}

extension BoardCanvasCoordinator {

    /// Seconds after its mint that an island joining a task is still moved into the task's area.
    static let adoptWindow: TimeInterval = 30
    /// Points, about one viewport width. A spot further away is not a better one.
    static let adoptMaxMove: Double = 1600

    func installTaskAreas() {
        canvas.onCloseTaskArea = { [weak self] id in self?.closeTaskArea(id) }
        canvas.onMoveTaskArea = { [weak self] id, offset in self?.moveTaskArea(id, by: offset) }
        boardTasks?.onChange(boardID: boardID) { [weak self] in self?.refreshTaskAreas() }
        refreshTaskAreas()
    }

    // MARK: - Placement

    func frameForNewIsland(id: String, type: String, size: BoardSize, parent: BoardRect?,
                           parentIslandID: String? = nil,
                           document islandDocument: IslandDocument?) -> BoardRect {
        // A parentless working island goes clear of every island instead of shifting the conversation row.
        let working: Bool
        if case .activity = islandDocument?.source { working = parent == nil } else { working = false }
        guard let store = boardTasks, !Self.staysOutOfTaskAreas(type) else {
            return frameOutsideTaskAreas(size: size, parent: parent, clear: working)
        }
        var reason = ""
        var task = taskForNewIsland(id: id, type: type, document: islandDocument)
        // A follow-up's working island is minted before its run links to a task; it goes in its parent's area.
        if task == nil, let parentIslandID, let parentTask = openTask(holding: parentIslandID, store: store) {
            task = parentTask
            reason = " reason=parent"
        }
        if let task {
            let frame = frameInTask(task, island: id, size: size)
            Trace.line("task area place task=\(BoardTaskStore.traceID(task.id)) island=\(id) "
                       + "frame=\(Self.rectText(frame))" + reason)
            store.addIsland(id, to: task.id, boardID: boardID)
            return frame
        }
        return frameOutsideTaskAreas(size: size, parent: parent, clear: working)
    }

    func openTask(holding islandID: String, store: BoardTaskStore) -> BoardTask? {
        if let task = store.task(forIsland: islandID, boardID: boardID), task.state == .open { return task }
        guard let area = canvas.taskAreas.first(where: { $0.islandIDs.contains(islandID) }),
              let task = store.task(area.id, boardID: boardID), task.state == .open else { return nil }
        return task
    }

    public func openTaskID(holding islandID: String) -> UUID? {
        guard let store = boardTasks else { return nil }
        return openTask(holding: islandID, store: store)?.id
    }

    /// True when the island is in that task afterwards; an island already in another open task stays.
    @discardableResult
    public func joinTask(of anchor: String, island islandID: String, cause: String) -> Bool {
        guard let store = boardTasks, let task = openTask(holding: anchor, store: store),
              var object = document[islandID], object.kind == .island,
              !Self.staysOutOfTaskAreas(object.island?.islandType ?? "") else { return false }
        if let current = openTask(holding: islandID, store: store) { return current.id == task.id }
        let frame = frameInTask(task, island: islandID, size: object.frame.size)
        if frame != object.frame {
            object.frame = frame
            _ = applyJournaled(CanvasWrite(op: .update(object), baseRevision: object.revision, author: .model))
            if let minted = recentMints[islandID] { recentMints[islandID] = (frame, minted.at) }
        }
        store.addIsland(islandID, to: task.id, boardID: boardID)
        Trace.line("task area join task=\(BoardTaskStore.traceID(task.id)) island=\(islandID) anchor=\(anchor) "
                   + "frame=\(Self.rectText(frame)) cause=\(cause)")
        refreshTaskAreas()
        return true
    }

    /// Without a parent, the island goes at the start of the conversation row and the row shifts
    /// right; shifted frames are journaled before the create.
    func frameOutsideTaskAreas(size: BoardSize, parent: BoardRect?, clear: Bool = false) -> BoardRect {
        let islands = document.objects.values.filter { $0.kind == .island }
        let areas = canvas.taskAreas.map(\.rect)
        let outside = islands.filter { object in !areas.contains { $0.intersects(object.frame) } }
        if clear { return IslandPlacer.place(size: size, parent: nil, occupied: islands.map(\.frame), avoid: areas) }
        guard parent == nil else {
            return IslandPlacer.place(size: size, parent: parent, occupied: outside.map(\.frame) + areas)
        }
        var row: [String: BoardRect] = [:]
        var fixed: [BoardRect] = areas
        // A presented island is never moved.
        for object in outside {
            if object.frame.minY == IslandPlacer.origin.y, object.id != canvas.presentedIslandID {
                row[object.id] = object.frame
            } else {
                fixed.append(object.frame)
            }
        }
        let result = IslandPlacer.prepend(size: size, row: row, fixed: fixed)
        for (id, frame) in result.moved.sorted(by: { $0.key < $1.key }) {
            guard var object = document[id], object.frame != frame else { continue }
            object.frame = frame
            if case .applied = applyJournaled(
                CanvasWrite(op: .update(object), baseRevision: object.revision, author: .model)
            ), let minted = recentMints[id] {
                // Our shift is not the person moving it: keep the mint record so a task linking moments later can adopt it.
                recentMints[id] = (frame, minted.at)
            }
        }
        return result.frame
    }

    func frameInTask(_ task: BoardTask, island id: String, size: BoardSize) -> BoardRect {
        let ownIDs = Set(Self.islandIDs(of: task)).subtracting([id])
        let islands = document.objects.values.filter { $0.kind == .island && $0.id != id }
        let own = islands.filter { ownIDs.contains($0.id) }.map(\.frame)
        let otherAreas = canvas.taskAreas.filter { $0.id != task.id }.map(\.rect)
        let others = islands.filter { !ownIDs.contains($0.id) }.map(\.frame) + otherAreas
        let traceTrip: TaskAreaLayout.GuardTrip = { blocker, fallback in
            Trace.line("task area place guard tripped task=\(BoardTaskStore.traceID(task.id)) island=\(id) "
                       + "blocker=\(blocker.map(Self.rectText) ?? "none") fallback=\(Self.rectText(fallback))")
        }
        if own.isEmpty {
            return TaskAreaLayout.placeFirst(size: size, islands: islands.map(\.frame), areas: otherAreas,
                                             onGuardTrip: traceTrip)
        }
        return TaskAreaLayout.placeNext(size: size, own: own, others: others, onGuardTrip: traceTrip)
    }

    static func staysOutOfTaskAreas(_ type: String) -> Bool {
        [NativeIslandCatalog.excalidraw.type, NativeIslandCatalog.activity.type, NativeIslandCatalog.debug.type,
         NativeIslandCatalog.talk.type].contains(type)
    }

    func taskForNewIsland(id: String, type: String, document islandDocument: IslandDocument?) -> BoardTask? {
        guard let store = boardTasks else { return nil }
        if let task = store.task(forIsland: id, boardID: boardID) {
            return task.state == .open ? task : nil
        }
        var runID = Self.runID(inIslandID: id)
        if runID == nil, case let .activity(run)? = islandDocument?.source { runID = run }
        if let runID, let task = store.task(forRun: runID, boardID: boardID) {
            return task.state == .open ? task : nil
        }
        if type == NativeIslandCatalog.document.type, let task = store.currentTask(boardID: boardID),
           task.state == .open {
            return task
        }
        return nil
    }

    static func runID(inIslandID id: String) -> UUID? {
        for prefix in ["working-", "preview-"] where id.hasPrefix(prefix) {
            return UUID(uuidString: String(id.dropFirst(prefix.count)))
        }
        return nil
    }

    func noteMinted(_ id: String) {
        guard let frame = document[id]?.frame else { return }
        let now = Date()
        recentMints = recentMints.filter { now.timeIntervalSince($0.value.at) < Self.adoptWindow }
        recentMints[id] = (frame, now)
        // An island minted before its task knew it is moved in on the store's next change.
    }

    // MARK: - Areas

    /// Called after every change to the board's tasks or islands, and when an agent's state changes.
    public func refreshTaskAreas() {
        guard !refreshingTaskAreas else { return }
        guard let store = boardTasks else {
            if !canvas.taskAreas.isEmpty { canvas.taskAreas = [] }
            return
        }
        refreshingTaskAreas = true
        defer { refreshingTaskAreas = false }

        adoptRecentIslands(store: store)

        var areas: [TaskArea] = []
        let open = store.tasks(boardID: boardID).filter { $0.state == .open }.sorted { $0.createdAt < $1.createdAt }
        for (order, task) in open.enumerated() {
            let onBoard = Self.islandIDs(of: task).filter {
                guard let object = document[$0], object.kind == .island else { return false }
                return !Self.staysOutOfTaskAreas(object.island?.islandType ?? "")
            }
            guard let rect = TaskAreaLayout.area(around: onBoard.compactMap { document[$0]?.frame }) else { continue }
            if task.area != rect { store.setArea(rect, slot: order, for: task.id, boardID: boardID) }
            if !shownTaskAreas.contains(task.id) {
                shownTaskAreas.insert(task.id)
                Trace.line("task area show task=\(BoardTaskStore.traceID(task.id)) rect=\(Self.rectText(rect)) "
                           + "islands=\(onBoard.count)")
            }
            let status = areaStatus(task, islands: onBoard)
            if lastTaskStatus[task.id] != status {
                Trace.line("task status task=\(BoardTaskStore.traceID(task.id)) "
                           + "\(lastTaskStatus[task.id]?.rawValue ?? "none")→\(status.rawValue)")
                lastTaskStatus[task.id] = status
            }
            areas.append(TaskArea(id: task.id, label: task.label, status: status, rect: rect, slot: order,
                                  islandIDs: onBoard, linksWhiteboard: task.linkedWhiteboard == true))
        }
        if canvas.taskAreas != areas { canvas.taskAreas = areas }
    }

    /// The task is no longer offered to `which_task`; its islands stay where they are and its agents keep running.
    public func closeTaskArea(_ taskID: UUID) {
        guard let store = boardTasks, let task = store.task(taskID, boardID: boardID) else { return }
        let islands = canvas.taskAreas.first { $0.id == taskID }?.islandIDs.count
            ?? Self.islandIDs(of: task).filter { document[$0] != nil }.count
        store.close(taskID, boardID: boardID)
        shownTaskAreas.remove(taskID)
        Trace.line("task area close task=\(BoardTaskStore.traceID(taskID)) islands=\(islands)")
        refreshTaskAreas()
    }

    /// Canvas units. A drop onto other islands is allowed and logged, not nudged.
    public func moveTaskArea(_ taskID: UUID, by offset: BoardSize) {
        guard offset != .zero, let area = canvas.taskAreas.first(where: { $0.id == taskID }) else { return }
        var moved = 0
        for id in area.islandIDs {
            guard var object = document[id], object.kind == .island else { continue }
            object.frame = object.frame.offsetBy(dx: offset.width, dy: offset.height)
            if case .applied = applyJournaled(
                CanvasWrite(op: .update(object), baseRevision: object.revision, author: .user)
            ) {
                moved += 1
                // The person placed it: no adoption moves it back.
                recentMints[id] = nil
            }
        }
        let target = area.rect.offsetBy(dx: offset.width, dy: offset.height)
        let others = canvas.taskAreas.filter { $0.id != taskID }.map(\.rect)
            + document.objects.values.filter { $0.kind == .island && !area.islandIDs.contains($0.id) }.map(\.frame)
        let overlaps = others.contains { $0.intersects(target) }
        Trace.line("task area move task=\(BoardTaskStore.traceID(taskID)) dx=\(Int(offset.width)) "
                   + "dy=\(Int(offset.height)) islands=\(moved) overlap=\(overlaps ? "yes" : "no")")
        refreshTaskAreas()
    }

    static func islandIDs(of task: BoardTask) -> [String] {
        var ids = task.islandIDs
        for run in task.runIDs {
            let key = run.uuidString.lowercased()
            for id in ["working-" + key, "preview-" + key] where !ids.contains(id) { ids.append(id) }
        }
        return ids
    }

    /// An island already in a good spot stays.
    private func adoptRecentIslands(store: BoardTaskStore) {
        let now = Date()
        for task in store.openTasks(boardID: boardID) {
            for id in Self.islandIDs(of: task) {
                guard var object = document[id], object.kind == .island, id != canvas.presentedIslandID,
                      !Self.staysOutOfTaskAreas(object.island?.islandType ?? "") else { continue }
                if !task.islandIDs.contains(id) { store.addIsland(id, to: task.id, boardID: boardID) }
                guard let minted = recentMints[id], now.timeIntervalSince(minted.at) < Self.adoptWindow,
                      object.frame == minted.frame,
                      let current = store.task(task.id, boardID: boardID) else { continue }
                let ownIDs = Set(Self.islandIDs(of: current)).subtracting([id])
                let islands = document.objects.values.filter { $0.kind == .island && $0.id != id }
                let own = islands.filter { ownIDs.contains($0.id) }.map(\.frame)
                let others = islands.filter { !ownIDs.contains($0.id) }.map(\.frame)
                    + canvas.taskAreas.filter { $0.id != task.id }.map(\.rect)
                if TaskAreaLayout.isClear(own + [object.frame], of: others) { continue }
                let frame = frameInTask(current, island: id, size: object.frame.size)
                guard frame != object.frame else { continue }
                // Move only to a clear spot no more than about a viewport away.
                let distance = hypot(frame.minX - object.frame.minX, frame.minY - object.frame.minY)
                guard TaskAreaLayout.isClear(own + [frame], of: others), distance <= Self.adoptMaxMove else {
                    Trace.line("task area adopt skipped task=\(BoardTaskStore.traceID(task.id)) island=\(id) "
                               + "frame=\(Self.rectText(frame)) distance=\(Int(distance))")
                    continue
                }
                object.frame = frame
                guard case .applied = applyJournaled(
                    CanvasWrite(op: .update(object), baseRevision: object.revision, author: .model)
                ) else { continue }
                recentMints[id] = (frame, minted.at)
                Trace.line("task area place task=\(BoardTaskStore.traceID(task.id)) island=\(id) "
                           + "frame=\(Self.rectText(frame)) moved=yes")
            }
        }
    }

    /// Work for the task went out another way, so an unsent, unedited draft is clutter.
    @discardableResult
    public func removeUnusedDrafts(of taskID: UUID, keeping: Set<SurfaceID> = []) -> Int {
        var removed = 0
        for object in document.objects.values where object.kind == .island && !keeping.contains(object.id) {
            guard let doc = editableDocument(object.id), doc.dispatchOrigin?.boardTask == taskID,
                  doc.sent == nil, DocumentKinds.shipped.kind(doc.kindID)?.send != nil else { continue }
            let edited = versions(object.id).contains {
                if case .person = $0.patch?.by { return true }
                return false
            }
            guard !edited, case .applied = removeIsland(islandID: object.id) else { continue }
            removed += 1
            Trace.line("task draft removed task=\(BoardTaskStore.traceID(taskID)) island=\(object.id)")
        }
        return removed
    }

    private func areaStatus(_ task: BoardTask, islands: [String]) -> BoardTask.AreaStatus {
        let runs = taskRunState?(task) ?? TaskRunState()
        if runs.needsYou { return .needsYou }
        if runs.running { return .running }
        let writing = islands.contains { document[$0]?.island?.document?.status == .streaming }
        if writing { return .running }
        // A just-opened task is still being handled, so it does not read "done".
        if task.runIDs.isEmpty, islands.isEmpty, Date().timeIntervalSince(task.updatedAt) < Self.adoptWindow {
            return .running
        }
        return BoardTask.AreaStatus(ended: runs.ended)
    }

    // MARK: - Showing an area

    /// Lets go of a focused or full-screen island first: the person asked for the move.
    @discardableResult
    public func showTaskArea(_ taskID: UUID) -> Bool {
        guard let area = canvas.taskAreas.first(where: { $0.id == taskID }) else {
            Trace.line("task show task=\(BoardTaskStore.traceID(taskID)): no area on the board")
            return false
        }
        if canvas.presentedIslandID != nil || canvas.focusedIslandID != nil { canvas.unfocus("task area shown") }
        let moved = canvas.fitArea(area.rect)
        Trace.line("task show task=\(BoardTaskStore.traceID(taskID)) rect=\(Self.rectText(area.rect)) moved=\(moved)")
        return moved
    }

    nonisolated static func rectText(_ rect: BoardRect) -> String {
        "\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width)),\(Int(rect.height))"
    }
}
