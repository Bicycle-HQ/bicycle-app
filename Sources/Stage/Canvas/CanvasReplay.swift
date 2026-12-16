import Foundation
import Base

/// Folds journal `canvasObject*` events into canvas state. Kept out of `JournalKit` so it is testable without SQLite.
public enum CanvasReplay {

    /// `skipped` counts rows whose `objectJSON` is not a valid `CanvasObject`; never fatal.
    public struct ReplayResult: Equatable, Sendable {
        public var objects: [String: CanvasObject]
        public var skipped: Int

        public init(objects: [String: CanvasObject] = [:], skipped: Int = 0) {
            self.objects = objects
            self.skipped = skipped
        }
    }

    private static let decoder = JSONDecoder()

    /// Events must be oldest-first. An update replaces only on a strictly higher `revision`, so a
    /// stale write cannot clobber newer state. Deletes are unconditional.
    public static func state(from events: [JournalEvent]) -> ReplayResult {
        var objects: [String: CanvasObject] = [:]
        var skipped = 0

        for event in events {
            switch event.kind {
            case let .canvasObjectCreated(payload):
                if let object = decode(payload) {
                    objects[payload.objectID] = object
                } else {
                    skipped += 1
                }

            case let .canvasObjectUpdated(payload):
                guard let object = decode(payload) else {
                    skipped += 1
                    break
                }
                let heldRevision = objects[payload.objectID]?.revision
                if heldRevision == nil || payload.revision > heldRevision! {
                    objects[payload.objectID] = object
                }

            case let .canvasObjectDeleted(payload):
                objects[payload.objectID] = nil

            case .comprehensionSignal, .dispatchSent, .correlated, .dispatchAbandoned,
                 .extractionStarted, .digestReady, .extractionFailed, .extractionInterrupted,
                 .factsRecorded, .factsAbandoned, .turn, .spokenUserTurn, .conversationEnded, .interrupted,
                 .conversationSummary,
                 .lookupStarted, .lookupAnswered, .lookupDelivered, .lookupFailed, .lookupCancelled, .quarantined,
                 .lookupAsked, .lookupQuestionAnswered, .turnRecorded, .turnOutcome, .boardSessionSaved,
                 .guess, .boardDeleted:
                break
            }
        }

        return ReplayResult(objects: objects, skipped: skipped)
    }

    private static func decode(_ payload: CanvasEventPayload) -> CanvasObject? {
        guard let data = payload.objectJSON.data(using: .utf8) else { return nil }
        return try? decoder.decode(CanvasObject.self, from: data)
    }
}
