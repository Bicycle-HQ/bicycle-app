import Foundation
import Base
import Stage
import RuntimeCore

/// Applies the engine's `board` commands to the host's real boards, which the engine reads through its board storage.
@MainActor
public final class BoardCommandApplier {
    private let board: @MainActor (UUID) -> BoardCanvasCoordinator?

    public init(board: @escaping @MainActor (UUID) -> BoardCanvasCoordinator?) {
        self.board = board
    }

    /// `false` when the board is not open, the island is missing, or the op is not taken here (page messages, unknown ops).
    @discardableResult
    public func apply(_ command: BoardCommand) -> Bool {
        switch command {
        case let .mintIsland(boardID, islandID, type, title, document, parentIslandID, size, frame):
            guard let coordinator = board(boardID) else { return missing(boardID, "mintIsland") }
            if let held = coordinator.document[islandID] {
                // A replayed island already here is no change.
                switch (held.island?.document, document) {
                case let (held?, incoming?): return Self.sameContent(held, incoming)
                case (nil, nil): return held.island != nil
                default: return false
                }
            }
            let result = coordinator.mintIsland(
                id: islandID, type: type, title: title, document: document, parentIslandID: parentIslandID,
                size: size.map { BoardSize(width: $0.width, height: $0.height) }, cause: "shared-core")
            guard case .applied = result else { return false }
            if let frame { coordinator.moveIsland(islandID, to: frame.boardRect.origin, cause: "shared-core") }
            return true
        case let .updateDocument(boardID, islandID, title, document):
            guard let coordinator = onBoard(boardID, islandID, "updateDocument") else { return false }
            return update(coordinator, islandID: islandID, title: title, document: document)
        case let .removeIsland(boardID, islandID):
            guard let coordinator = onBoard(boardID, islandID, "removeIsland") else { return false }
            return Self.applied(coordinator.removeIsland(islandID: islandID))
        case let .setMinimized(boardID, islandID, minimized):
            guard let coordinator = onBoard(boardID, islandID, "setMinimized") else { return false }
            return Self.applied(coordinator.setMinimized(islandID: islandID, minimized))
        case let .setFrame(boardID, islandID, frame):
            guard let coordinator = onBoard(boardID, islandID, "setFrame") else { return false }
            return coordinator.moveIsland(islandID, to: frame.boardRect.origin, cause: "shared-core")
        case let .addEdge(boardID, from, to, label):
            guard let coordinator = board(boardID) else { return missing(boardID, "addEdge") }
            guard coordinator.document[from] != nil, coordinator.document[to] != nil else { return false }
            return Self.applied(coordinator.addConversationEdge(from: from, to: to, label: label))
        case let .show(boardID, address, takeCamera):
            guard let coordinator = board(boardID) else { return missing(boardID, "show") }
            coordinator.show(address, takeCamera: takeCamera)
            return true
        case let .islandMessage(boardID, islandID, message):
            guard let coordinator = board(boardID) else { return missing(boardID, "islandMessage") }
            guard coordinator.document[islandID] != nil,
                  let data = try? JSONEncoder().encode(message),
                  let outbound = try? JSONDecoder().decode(IslandOutbound.self, from: data) else { return false }
            if !outbound.carriesBoardState { coordinator.host(for: islandID).send(outbound) }
            return true
        case .removeEdge, .unknown:
            return false
        }
    }

    /// The engine's laid-out batch drawn again on the host's whiteboard, so walks move there as they do in the engine.
    public func apply(_ batch: WhiteboardCommand, registry: CanvasCoordinatorRegistry) async -> Bool {
        guard board(batch.boardID) != nil else { return missing(batch.boardID, "whiteboard") }
        let drawer = CanvasDrawer(registry: registry, boardID: batch.boardID, graph: NoCodeGraph())
        return await drawer.draw(batch.operations, allowingClear: true, cancellation: nil).wrote
    }

    /// Each host counts its own revisions.
    private static func sameContent(_ held: IslandDocument, _ incoming: IslandDocument) -> Bool {
        var incoming = incoming
        incoming.revision = held.revision
        return held == incoming
    }

    private func update(_ coordinator: BoardCanvasCoordinator, islandID: String, title: String?,
                        document: IslandDocument) -> Bool {
        guard coordinator.document[islandID]?.island?.document != nil else { return false }
        let journal = document.status != .streaming
        let result = coordinator.updateDocument(islandID: islandID, journal: journal, title: title) { held in
            // The host's board counts its own revisions.
            let revision = held.revision
            held = document
            held.revision = revision
        }
        return Self.applied(result)
    }

    private func onBoard(_ boardID: UUID, _ islandID: String, _ op: String) -> BoardCanvasCoordinator? {
        guard let coordinator = board(boardID) else {
            _ = missing(boardID, op)
            return nil
        }
        return coordinator.document[islandID] != nil ? coordinator : nil
    }

    private func missing(_ boardID: UUID, _ op: String) -> Bool {
        Trace.line("shared-core: \(op) for board \(boardID.uuidString.prefix(8)), which is not open here; dropped")
        return false
    }

    private static func applied(_ result: ApplyResult) -> Bool {
        if case .applied = result { return true }
        return false
    }
}
