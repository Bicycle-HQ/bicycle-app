import Base
import Foundation

/// Lossy on purpose: drops fields other views already show (costs, windows, card ids) so it stays readable.
public struct TranscriptEntry: Identifiable, Sendable, Equatable {
    /// The row id rather than a uuid: it sorts same-millisecond rows and stays stable across re-folds for SwiftUI.
    public let id: Int64
    public let at: Date
    public let kind: Kind
    /// Empty except on Canvas replies, and on replies recorded before the field existed.
    public internal(set) var islandIDs: [String]

    public init(id: Int64, at: Date, kind: Kind, islandIDs: [String] = []) {
        self.id = id
        self.at = at
        self.kind = kind
        self.islandIDs = islandIDs
    }

    public enum Kind: Sendable, Equatable {
        case turn(speaker: JournalEvent.Speaker, text: String)
        case ended(by: JournalEvent.Speaker)
        /// Its own row, not a turn: the interrupting words were never a turn of their own.
        case interrupted(heard: String, by: String)
        case summary(ConversationSummary)
        case lookupStarted(runID: UUID, verb: LookupVerb, brief: String)
        case lookupAnswered(runID: UUID, spoken: String)
        case lookupFailed(runID: UUID, reason: String)
        case lookupCancelled(runID: UUID)
        case dispatchSent(token: String, brief: String)
        /// `how` is "finished" when correlated, else the abandonment reason.
        case dispatchClosed(token: String, how: String)
        case image(objectID: String, filename: String, data: Data)
    }
}

extension Journal {
    /// Uses the same column as `scopedRows` so the pane and the model agree on what was said. Skips
    /// card lifecycle and `.quarantined` rows.
    public func transcript(_ scope: ConversationScope) throws -> [TranscriptEntry] {
        let events = switch scope {
        case let .board(id, _): try events(boardID: id)
        case let .session(id): try events(sessionID: id)
        }
        var entries: [TranscriptEntry] = []
        // An island made between two user turns belongs to that turn's Canvas reply, or the next one if the reply came later.
        var reply: Int?
        var createdBeforeReply: [String] = []
        for event in Self.foldingSpokenTurns(events) {
            if case let .canvasObjectCreated(payload) = event.kind, Self.isModelIsland(payload) {
                if let reply {
                    if !entries[reply].islandIDs.contains(payload.objectID) {
                        entries[reply].islandIDs.append(payload.objectID)
                    }
                } else if !createdBeforeReply.contains(payload.objectID) {
                    createdBeforeReply.append(payload.objectID)
                }
                continue
            }
            guard let id = event.id, let kind = Self.transcriptKind(event.kind) else { continue }
            var entry = TranscriptEntry(id: id, at: event.at, kind: kind)
            if case let .turn(speaker, _, islands) = event.kind {
                switch speaker {
                case .user:
                    reply = nil
                    createdBeforeReply = []
                case .canvas:
                    var ids = createdBeforeReply
                    for island in islands ?? [] where !ids.contains(island) { ids.append(island) }
                    entry.islandIDs = ids
                    createdBeforeReply = []
                    reply = entries.count
                case .agent:
                    break
                }
            }
            entries.append(entry)
        }
        return entries
    }

    private static func isModelIsland(_ payload: CanvasEventPayload) -> Bool {
        guard payload.author != CanvasObject.Author.user.rawValue,
              let object = try? JSONDecoder().decode(KindOnly.self, from: Data(payload.objectJSON.utf8))
        else { return false }
        return object.kind == "island"
    }

    private struct KindOnly: Decodable { let kind: String }

    /// No `default`, so a new event kind cannot be silently dropped.
    private static func transcriptKind(_ kind: JournalEvent.Kind) -> TranscriptEntry.Kind? {
        switch kind {
        case let .turn(speaker, text, _):
            return .turn(speaker: speaker, text: text)
        case let .conversationEnded(by):
            return .ended(by: by)
        case let .interrupted(heard, by):
            return .interrupted(heard: heard, by: by)
        case let .conversationSummary(summary):
            return .summary(summary)
        case let .lookupStarted(runID, brief, _, _, verb):
            return .lookupStarted(runID: runID, verb: verb, brief: brief)
        case let .lookupAnswered(runID, spoken, _, _, _, _, _):
            return .lookupAnswered(runID: runID, spoken: spoken)
        case let .lookupFailed(runID, reason):
            return .lookupFailed(runID: runID, reason: reason)
        case let .lookupCancelled(runID):
            return .lookupCancelled(runID: runID)
        case let .dispatchSent(token, brief, _):
            return .dispatchSent(token: token, brief: brief)
        case let .correlated(token, _, _, _):
            return .dispatchClosed(token: token, how: "finished")
        case let .dispatchAbandoned(token, reason):
            return .dispatchClosed(token: token, how: reason)
        case let .canvasObjectCreated(payload):
            return imageKind(payload)
        case .spokenUserTurn, .extractionStarted, .digestReady, .extractionFailed, .extractionInterrupted,
             .factsRecorded, .factsAbandoned, .quarantined, .lookupDelivered, .lookupAsked, .lookupQuestionAnswered,
             .turnRecorded, .turnOutcome, .boardSessionSaved,
             .canvasObjectUpdated, .canvasObjectDeleted, .comprehensionSignal,
             .guess, .boardDeleted:
            return nil
        }
    }

    private static let canvasDecoder = JSONDecoder()

    /// The substring test runs first so the two-second reload does not decode every canvas row.
    private static func imageKind(_ payload: CanvasEventPayload) -> TranscriptEntry.Kind? {
        let imageType = "\"islandType\":\"\(NativeIslandCatalog.image.type)\""
        guard payload.objectJSON.contains(imageType),
              let json = payload.objectJSON.data(using: .utf8),
              let object = try? canvasDecoder.decode(CanvasObject.self, from: json),
              let island = object.island,
              island.islandType == NativeIslandCatalog.image.type,
              let data = island.imageData
        else { return nil }
        return .image(objectID: object.id,
                      filename: island.imageFilename ?? object.label ?? "Image",
                      data: data)
    }
}
