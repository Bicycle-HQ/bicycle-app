import Foundation
import Base
import Stage

/// Each board's document lives in a real `BoardCanvasCoordinator`; every island change goes out as a `CoreCommand.board` diff. The host never lays out.
@MainActor
public final class RecordingBoardSurface: BoardSurfaces {
    public let registry: CanvasCoordinatorRegistry
    private var coordinators: [UUID: BoardCanvasCoordinator] = [:]
    private var sentIslands: [UUID: [String: CanvasObject]] = [:]
    private var sentEdges: [UUID: [String: (from: String, to: String)]] = [:]
    private let emit: @MainActor (CoreCommand) -> Void
    /// Opening a board (replay, default islands) is not a change.
    public var onChanged: (@MainActor (UUID) -> Void)?

    public init(registry: CanvasCoordinatorRegistry = CanvasCoordinatorRegistry(),
                emit: @escaping @MainActor (CoreCommand) -> Void) {
        self.registry = registry
        self.emit = emit
    }

    /// The islands it opens with are sent at once.
    @discardableResult
    public func open(_ boardID: UUID, sessionID: String, events: [JournalEvent] = [],
                     appendEvent: @escaping (JournalEvent) -> Void = { _ in }) -> BoardCanvasCoordinator {
        if let open = coordinators[boardID] { return open }
        let emit = emit
        let coordinator = BoardCanvasCoordinator(
            boardID: boardID, sessionID: sessionID, events: events, appendEvent: appendEvent,
            narrationSink: { _ in }, sendToPage: { islandID, message in
                guard let message = Self.json(message) else {
                    Trace.line("board: island message for \(islandID) does not encode; dropped")
                    return
                }
                emit(.board(.islandMessage(boardID: boardID, islandID: islandID, message: message)))
            })
        coordinators[boardID] = coordinator
        registry.register(coordinator, for: boardID)
        coordinator.onDocumentChanged = { [weak self] in
            self?.sync(boardID)
            self?.onChanged?(boardID)
        }
        // What the person has selected reaches the registry the turn's context reads per turn.
        let registry = registry
        coordinator.onSelectionChanged = { [weak coordinator] in
            guard let coordinator else { return }
            registry.updateSelection(anchor: coordinator.selectedAnchor, text: coordinator.selectedTextForTurn,
                                     sketch: coordinator.sketchSelectionForPrompt, for: boardID)
        }
        sync(boardID)
        return coordinator
    }

    /// Each page re-pushes its document when it posts `ready`.
    public func replay(_ boardID: UUID) {
        sentIslands[boardID] = [:]
        sentEdges[boardID] = [:]
        sync(boardID)
    }

    public func coordinator(for boardID: UUID) -> BoardCanvasCoordinator? { coordinators[boardID] }

    // MARK: BoardSurfaces

    public func surface(for boardID: UUID) -> (any IslandSurface)? { coordinators[boardID] }

    public func unregister(_ boardID: UUID) {
        registry.unregister(boardID)
        coordinators[boardID] = nil
        sentIslands[boardID] = nil
        sentEdges[boardID] = nil
    }

    // MARK: The diff

    public func sync(_ boardID: UUID) {
        guard let coordinator = coordinators[boardID] else { return }
        let objects = coordinator.document.objects
        let islands = objects.values.filter { $0.kind == .island && $0.island != nil }
        var sent = sentIslands[boardID] ?? [:]
        let current = Set(islands.map(\.id))

        for id in sent.keys.sorted() where !current.contains(id) {
            emit(.board(.removeIsland(boardID: boardID, islandID: id)))
            sent[id] = nil
        }
        for island in Self.mintOrder(islands) {
            guard let payload = island.island else { continue }
            guard let before = sent[island.id] else {
                emit(.board(.mintIsland(
                    boardID: boardID, islandID: island.id, type: payload.islandType, title: island.label ?? "",
                    document: payload.document, parentIslandID: payload.document?.parentIslandID,
                    size: CoreSize(width: Double(island.frame.width), height: Double(island.frame.height)),
                    frame: CoreRect(island.frame))))
                if payload.minimized {
                    emit(.board(.setMinimized(boardID: boardID, islandID: island.id, minimized: true)))
                }
                sent[island.id] = island
                continue
            }
            if let document = payload.document,
               document != before.island?.document || island.label != before.label {
                emit(.board(.updateDocument(boardID: boardID, islandID: island.id,
                                            title: island.label != before.label ? island.label : nil,
                                            document: document)))
            }
            if payload.minimized != before.island?.minimized {
                emit(.board(.setMinimized(boardID: boardID, islandID: island.id, minimized: payload.minimized)))
            }
            if island.frame != before.frame {
                emit(.board(.setFrame(boardID: boardID, islandID: island.id, frame: CoreRect(island.frame))))
            }
            sent[island.id] = island
        }
        sentIslands[boardID] = sent

        var edges = sentEdges[boardID] ?? [:]
        var live: Set<String> = []
        for edge in objects.values.filter({ $0.kind == .edge }).sorted(by: { $0.id < $1.id }) {
            guard let payload = edge.edge, current.contains(payload.from), current.contains(payload.to) else { continue }
            live.insert(edge.id)
            guard edges[edge.id] == nil else { continue }
            emit(.board(.addEdge(boardID: boardID, from: payload.from, to: payload.to,
                                 label: payload.edgeLabel ?? edge.label ?? "")))
            edges[edge.id] = (payload.from, payload.to)
        }
        for (id, ends) in edges.sorted(by: { $0.key < $1.key }) where !live.contains(id) {
            emit(.board(.removeEdge(boardID: boardID, from: ends.from, to: ends.to)))
            edges[id] = nil
        }
        sentEdges[boardID] = edges
    }

    // MARK: Island pages

    static func json(_ message: IslandOutbound) -> JSONValue? {
        guard let data = try? JSONEncoder().encode(message) else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: data)
    }

    /// `false` when no open board holds the island or the message does not decode.
    @discardableResult
    public func pageMessage(islandID: String, _ message: JSONValue, boardID: UUID? = nil) -> Bool {
        guard let boardID = board(holding: islandID, on: boardID), let coordinator = coordinators[boardID],
              let inbound = Self.inbound(message) else { return false }
        let host = coordinator.host(for: islandID)
        if case .unknown("ready", _) = inbound {
            // A page remounted on the web is a new page, so its `ready` pushes the whole document again.
            host.beginLoad()
        }
        host.handle(inbound: inbound)
        return true
    }

    /// No `type` but an `actionType` is an `action` (`params` a JSON string or an object).
    static func inbound(_ message: JSONValue) -> IslandInbound? {
        guard case var .object(fields) = message else { return nil }
        if fields["type"] == nil, fields["actionType"] != nil { fields["type"] = "action" }
        if case let .object(params)? = fields["params"],
           let data = try? CoreProtocol.makeEncoder().encode(JSONValue.object(params)) {
            fields["params"] = .string(String(decoding: data, as: UTF8.self))
        }
        if fields["type"] == "action" {
            if fields["params"] == nil { fields["params"] = "{}" }
            if fields["message"] == nil { fields["message"] = "" }
        }
        guard let data = try? JSONEncoder().encode(JSONValue.object(fields)) else { return nil }
        return try? JSONDecoder().decode(IslandInbound.self, from: data)
    }

    // MARK: The person's gestures

    public func board(holding islandID: String, on boardID: UUID? = nil) -> UUID? {
        if let boardID {
            return coordinators[boardID]?.document[islandID]?.kind == .island ? boardID : nil
        }
        return coordinators.keys.sorted { $0.uuidString < $1.uuidString }
            .first { coordinators[$0]?.document[islandID]?.kind == .island }
    }

    /// `false` when it named no open board or island. A default island cannot be closed; it is answered with `setFrame`.
    @discardableResult
    public func apply(_ event: BoardEventDTO) -> Bool {
        guard let coordinator = coordinators[event.boardID] else { return false }
        let boardID = event.boardID
        if event.kind == .select {
            if let id = event.islandIDs.first, event.islandIDs.count == 1, coordinator.document[id] != nil {
                coordinator.canvas.capture(id)
            } else {
                coordinator.canvas.unfocus("web selection cleared")
            }
            return true
        }
        guard let id = event.islandIDs.first, let object = coordinator.document[id], object.kind == .island else {
            return false
        }
        let before = sentIslands[boardID]?[id]
        switch event.kind {
        case .move, .resize:
            guard let target = event.frame?.boardRect else { return false }
            let controller: IslandFrameController = coordinator.frameController
            if target.origin != object.frame.origin {
                controller.beginDrag(id: id)
                controller.drag(to: object.frame.origin)
                controller.drag(to: target.origin)
                controller.endDrag()
            }
            if let moved = coordinator.document[id], target.size != moved.frame.size {
                controller.beginResize(id: id, corner: .bottomRight)
                controller.resize(to: BoardPoint(x: moved.frame.minX + target.size.width,
                                                 y: moved.frame.minY + target.size.height))
                controller.endResize()
            }
            sync(boardID)
            if let now = coordinator.document[id], sentIslands[boardID]?[id]?.frame == before?.frame {
                // The gesture still gets its answer.
                emit(.board(.setFrame(boardID: boardID, islandID: id, frame: CoreRect(now.frame))))
            }
        case .minimize:
            let wanted = event.minimized ?? !(object.island?.minimized ?? false)
            if object.island?.minimized != wanted { coordinator.frameController.toggleMinimized(id: id) }
            sync(boardID)
            if let now = coordinator.document[id]?.island, sentIslands[boardID]?[id]?.island?.minimized
                == before?.island?.minimized {
                emit(.board(.setMinimized(boardID: boardID, islandID: id, minimized: now.minimized)))
            }
        case .close:
            if coordinator.canRemoveIsland(id) {
                coordinator.removeIsland(islandID: id)
                sync(boardID)
            } else {
                Trace.line("board: close refused id=\(id) (a default island stays)")
                emit(.board(.setFrame(boardID: boardID, islandID: id, frame: CoreRect(object.frame))))
            }
        default:
            return false
        }
        return true
    }

    /// Parents before their children, then by id.
    static func mintOrder(_ islands: [CanvasObject]) -> [CanvasObject] {
        let byID = Dictionary(islands.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func depth(_ island: CanvasObject) -> Int {
            var depth = 0
            var parent = island.island?.document?.parentIslandID
            var seen: Set<String> = [island.id]
            while let id = parent, let next = byID[id], !seen.contains(id) {
                seen.insert(id)
                depth += 1
                parent = next.island?.document?.parentIslandID
            }
            return depth
        }
        return islands.sorted { (depth($0), $0.id) < (depth($1), $1.id) }
    }
}
