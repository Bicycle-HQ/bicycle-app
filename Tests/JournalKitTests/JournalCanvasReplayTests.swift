import Foundation
import Testing
import Base
import Stage
@testable import JournalKit

// `CanvasReplay.state(from:)` folds journal events into canvas state, including out-of-order revisions and corrupt payloads.

private let session = "sess-1"

private func objectJSON(id: String, revision: Int, label: String, author: String = "user") -> String {
    #"{"id":"\#(id)","kind":"note","x":0,"y":0,"width":10,"height":10,"label":"\#(label)","revision":\#(revision),"author":"\#(author)"}"#
}

private func payload(id: String, revision: Int, label: String, author: String = "user") -> CanvasEventPayload {
    CanvasEventPayload(objectID: id, objectJSON: objectJSON(id: id, revision: revision, label: label, author: author), revision: revision, author: author)
}

private func created(_ id: String, _ revision: Int, _ label: String) -> JournalEvent.Kind {
    .canvasObjectCreated(payload(id: id, revision: revision, label: label))
}

private func updated(_ id: String, _ revision: Int, _ label: String) -> JournalEvent.Kind {
    .canvasObjectUpdated(payload(id: id, revision: revision, label: label))
}

private func deleted(_ id: String, _ revision: Int, _ label: String) -> JournalEvent.Kind {
    .canvasObjectDeleted(payload(id: id, revision: revision, label: label))
}

/// Appends `kinds` to a fresh in-memory journal, reads them back through the public API, and folds them.
private func replay(_ kinds: [JournalEvent.Kind]) throws -> CanvasReplay.ReplayResult {
    let j = try Journal.inMemory()
    for k in kinds { try j.append(JournalEvent(sessionID: session, kind: k)) }
    return CanvasReplay.state(from: try j.events(sessionID: session))
}

@Suite("CanvasReplay — journal events fold into canvas state (VOI-27/51 B2)")
struct JournalCanvasReplayTests {

    @Test("empty journal replays to empty state")
    func emptyJournal() throws {
        let result = try replay([])
        #expect(result.objects.isEmpty)
        #expect(result.skipped == 0)
    }

    @Test("a scripted create/update/delete sequence reconstructs exactly")
    func createUpdateDeleteSequence() throws {
        let result = try replay([
            created("obj-1", 1, "first"),
            created("obj-2", 1, "other"),
            updated("obj-1", 2, "second"),
            deleted("obj-2", 1, "other"),
        ])
        #expect(result.objects.count == 1)
        #expect(result.objects["obj-1"]?.label == "second")
        #expect(result.objects["obj-1"]?.revision == 2)
        #expect(result.objects["obj-2"] == nil)
        #expect(result.skipped == 0)
    }

    @Test("an out-of-order lower-revision update does not clobber the held object")
    func outOfOrderUpdateDoesNotClobber() throws {
        let result = try replay([
            created("obj-1", 5, "current"),
            updated("obj-1", 3, "stale — arrived late"),
        ])
        #expect(result.objects["obj-1"]?.label == "current")
        #expect(result.objects["obj-1"]?.revision == 5)
    }

    @Test("an update carrying the SAME revision as the held object also does not clobber")
    func equalRevisionUpdateDoesNotClobber() throws {
        let result = try replay([
            created("obj-1", 2, "current"),
            updated("obj-1", 2, "same revision, different content"),
        ])
        #expect(result.objects["obj-1"]?.label == "current")
    }

    @Test("a higher-revision update DOES replace the held object")
    func higherRevisionUpdateReplaces() throws {
        let result = try replay([
            created("obj-1", 1, "first"),
            updated("obj-1", 2, "newer"),
        ])
        #expect(result.objects["obj-1"]?.label == "newer")
        #expect(result.objects["obj-1"]?.revision == 2)
    }

    @Test("corrupt objectJSON on a created event is skipped and counted, the rest of replay unaffected")
    func corruptCreatedPayloadSkippedAndCounted() throws {
        let j = try Journal.inMemory()
        try j.append(JournalEvent(sessionID: session, kind: .canvasObjectCreated(
            CanvasEventPayload(objectID: "bad-1", objectJSON: "not json at all", revision: 1, author: "user"))))
        try j.append(JournalEvent(sessionID: session, kind: created("obj-1", 1, "good")))
        let result = CanvasReplay.state(from: try j.events(sessionID: session))

        #expect(result.skipped == 1)
        #expect(result.objects["bad-1"] == nil)
        #expect(result.objects["obj-1"]?.label == "good")
        #expect(result.objects.count == 1)
    }

    @Test("corrupt objectJSON on an updated event is skipped and counted, leaving the previously-held object intact")
    func corruptUpdatedPayloadSkippedAndCounted() throws {
        let j = try Journal.inMemory()
        try j.append(JournalEvent(sessionID: session, kind: created("obj-1", 1, "first")))
        try j.append(JournalEvent(sessionID: session, kind: .canvasObjectUpdated(
            CanvasEventPayload(objectID: "obj-1", objectJSON: "{not valid", revision: 2, author: "user"))))
        let result = CanvasReplay.state(from: try j.events(sessionID: session))

        #expect(result.skipped == 1)
        #expect(result.objects["obj-1"]?.label == "first")
        #expect(result.objects["obj-1"]?.revision == 1)
    }

    @Test("comprehensionSignal events are ignored by this fold")
    func comprehensionSignalsIgnored() throws {
        let result = try replay([
            created("obj-1", 1, "first"),
            .comprehensionSignal(anchorKind: "card", anchorID: "obj-1", signalCase: "understood", detail: "looks right"),
            .comprehensionSignal(anchorKind: "card", anchorID: "obj-2", signalCase: "confused", detail: nil),
        ])
        #expect(result.objects.count == 1)
        #expect(result.objects["obj-1"] != nil)
        #expect(result.skipped == 0)
    }

    @Test("non-canvas event kinds do not affect the fold at all")
    func otherKindsIgnored() throws {
        let j = try Journal.inMemory()
        try j.append(JournalEvent(sessionID: session, kind: .turn(speaker: .user, text: "hi")))
        try j.append(JournalEvent(sessionID: session, kind: created("obj-1", 1, "first")))
        try j.append(JournalEvent(sessionID: session, kind: .conversationEnded(by: .canvas)))
        let result = CanvasReplay.state(from: try j.events(sessionID: session))
        #expect(result.objects.count == 1)
        #expect(result.skipped == 0)
    }

    @Test("a quarantined row (undecodable JournalEvent.Kind itself) is not double-counted by this fold")
    func quarantinedJournalRowNotDoubleCounted() throws {
        let j = try Journal.inMemory()
        try j.append(JournalEvent(sessionID: session, kind: created("obj-1", 1, "first")))
        try j.append(JournalEvent(sessionID: session, kind: created("obj-2", 1, "second")))
        try j.corruptLastRowForTesting()   // corrupts the row itself, not the CanvasEventPayload
        let events = try j.events(sessionID: session)
        let result = CanvasReplay.state(from: events)

        // The journal decode already quarantined the corrupt row, so `skipped` stays zero.
        #expect(result.skipped == 0)
        #expect(result.objects.count == 1)
        #expect(result.objects["obj-1"]?.label == "first")
    }
}
