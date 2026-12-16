import Foundation
import Base

public struct DocumentVersion: Equatable, Sendable {
    public var version: Int
    public var blocks: [EditableBlock]
    /// `nil` for the first version.
    public var patch: Patch?
    public var at: Date

    public init(version: Int, blocks: [EditableBlock], patch: Patch?, at: Date) {
        self.version = version
        self.blocks = blocks
        self.patch = patch
        self.at = at
    }
}

/// Rebuilds each document island's versions from journaled object events; a move or minimize is not a version.
public enum EditableHistory {
    private static let decoder = JSONDecoder()

    public static func build(from events: [JournalEvent]) -> [SurfaceID: [DocumentVersion]] {
        var history: [SurfaceID: [DocumentVersion]] = [:]
        for event in events {
            let payload: CanvasEventPayload
            switch event.kind {
            case .canvasObjectCreated(let created): payload = created
            case .canvasObjectUpdated(let updated): payload = updated
            case .canvasObjectDeleted(let deleted):
                history[deleted.objectID] = nil
                continue
            default: continue
            }
            guard let data = payload.objectJSON.data(using: .utf8),
                  let object = try? decoder.decode(CanvasObject.self, from: data),
                  let editable = object.island?.editable else { continue }
            if history[payload.objectID]?.last?.version == editable.version { continue }
            history[payload.objectID, default: []].append(
                DocumentVersion(version: editable.version, blocks: editable.blocks,
                                patch: editable.lastPatch, at: event.at))
        }
        return history
    }

    /// Versions an undo undid or made; a later undo skips both to go further back. Read from `Patch.undoes`, so it survives relaunch.
    public static func versionsUsedByUndo(_ versions: [DocumentVersion]) -> Set<Int> {
        var used: Set<Int> = []
        for version in versions {
            guard let undone = version.patch?.undoes else { continue }
            used.insert(undone)
            used.insert(version.version)
        }
        return used
    }
}
