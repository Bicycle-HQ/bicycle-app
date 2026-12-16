import Foundation
import Base
import RuntimeCore

/// The one minting rule for a board copy: Duplicate Board on the Mac and a public board copied into
/// another account.
public enum BoardCopy {
    public static func copy(snapshot: BoardSnapshot, ledger: [JournalEvent],
                            to newBoardID: UUID) -> (BoardSnapshot, [JournalEvent]) {
        var remap = BoardIDRemap(boardID: snapshot.boardID, to: newBoardID)
        for object in snapshot.objects { mintIDs(of: object, into: &remap) }
        for event in ledger { mintIDs(of: event.kind, into: &remap) }

        var copy = BoardSnapshot(boardID: newBoardID, title: snapshot.title, titledByPerson: snapshot.titledByPerson,
                                 revision: 1, updatedAt: snapshot.updatedAt)
        copy.objects = snapshot.objects.map { (try? remap.rewrite($0)) ?? $0 }
        let events = ledger.map { event -> JournalEvent in
            var moved = (try? remap.rewrite(event)) ?? event
            moved.id = nil
            return moved
        }
        return (copy, events)
    }

    public static func mintIDs(of kind: JournalEvent.Kind, into remap: inout BoardIDRemap) {
        switch kind {
        case let .dispatchSent(token, _, _), let .dispatchAbandoned(token, _):
            remap.mint(uuidsIn: token)
        case let .correlated(token, cardID, _, _):
            remap.mint(uuidsIn: token)
            remap.mint(uuidsIn: cardID.uuidString)
        case let .lookupStarted(runID, _, _, _, _), let .lookupAnswered(runID, _, _, _, _, _, _),
             let .lookupDelivered(runID), let .lookupFailed(runID, _), let .lookupCancelled(runID),
             let .lookupAsked(runID, _), let .lookupQuestionAnswered(runID, _):
            remap.mint(uuidsIn: runID.uuidString)
        case let .turnRecorded(op, _), let .turnOutcome(op, _, _):
            remap.mint(uuidsIn: op.uuidString)
        case let .canvasObjectCreated(payload), let .canvasObjectUpdated(payload), let .canvasObjectDeleted(payload):
            remap.mint(objectID: payload.objectID)
            if let object = try? JSONDecoder().decode(CanvasObject.self, from: Data(payload.objectJSON.utf8)) {
                mintIDs(of: object, into: &remap)
            }
        case let .guess(islandID, _, _, _, _, runID):
            remap.mint(objectID: islandID)
            if let runID { remap.mint(uuidsIn: runID.uuidString) }
        default:
            if let card = kind.cardID { remap.mint(uuidsIn: card.uuidString) }
        }
    }

    private static func mintIDs(of object: CanvasObject, into remap: inout BoardIDRemap) {
        remap.mint(objectID: object.id)
        if case let .authored(jobID, _)? = object.island?.document?.source {
            remap.mint(uuidsIn: jobID.uuidString)
        }
    }
}
