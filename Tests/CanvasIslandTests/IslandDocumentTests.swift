import Foundation
import Testing
@testable import Base

// VOI-28, the generative-UI ticket, task 4: `IslandDocument` is the second
// optional payload an island can carry — a streamed openui-lang document,
// living beside (never instead of) `IslandScene`.

@Suite("IslandDocument")
struct IslandDocumentTests {
    @Test("round-trips through JSON with every field, sorted keys")
    func roundTrip() throws {
        let doc = IslandDocument(text: "root = Card([])", revision: 3, status: .failed(reason: "boom"),
                                 source: .authored(jobID: UUID(), model: "claude-sonnet-5"),
                                 parentIslandID: "working-1", anchor: .init(islandID: "answer-1", block: "s2"), spoken: "done",
                                 amendments: [
                                    .init(jobID: UUID().uuidString, question: "why ninety seconds?",
                                          anchorBlockID: "s2", revision: 4,
                                          at: Date(timeIntervalSince1970: 1_800_000_000), closedByAgent: false),
                                    .init(jobID: UUID().uuidString, question: "and the parser?",
                                          anchorBlockID: nil, revision: 5,
                                          at: Date(timeIntervalSince1970: 1_800_000_060), closedByAgent: true),
                                 ])
        let data = try JSONEncoder().encode(doc)
        #expect(try JSONDecoder().decode(IslandDocument.self, from: data) == doc)
    }

    /// The stamp is an ISO-8601 string rather than the encoder's default
    /// seconds-since-2001 double: a journal row is read by people, and by
    /// tools that are not this decoder.
    @Test("an amendment's stamp is written as ISO-8601")
    func amendmentStampIsISO8601() throws {
        let doc = IslandDocument(source: .activity(runID: UUID()), amendments: [
            .init(jobID: "j", question: "q", anchorBlockID: nil, revision: 1,
                  at: Date(timeIntervalSince1970: 1_800_000_000), closedByAgent: false),
        ])
        let json = String(decoding: try JSONEncoder().encode(doc), as: UTF8.self)
        #expect(json.contains("2027-01-15T"), "expected an ISO-8601 stamp in \(json)")
    }

    /// Every document journaled before this field existed has no `amendments`
    /// key at all, and every one of them still has to decode.
    @Test("a document journaled before amendments existed decodes with none")
    func amendmentsAreAbsentTolerant() throws {
        // Built by dropping the key from a document this encoder wrote, so
        // the rest of the row is exactly what the journal really holds.
        let encoded = try JSONEncoder().encode(
            IslandDocument(text: "root = Card([])", revision: 2, status: .complete,
                           source: .activity(runID: UUID())))
        var object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "amendments")
        let document = try JSONDecoder().decode(
            IslandDocument.self, from: try JSONSerialization.data(withJSONObject: object))
        #expect(document.amendments.isEmpty)
        #expect(document.revision == 2)
    }

    @Test("scenario state round-trips and older documents default it empty")
    func scenariosRoundTripAndDefault() throws {
        let doc = IslandDocument(source: .activity(runID: UUID()), scenarios: [
            .init(statementID: "loan", schemaKey: "schema-v1", values: ["rate": 0.05])
        ])
        let data = try JSONEncoder().encode(doc)
        #expect(try JSONDecoder().decode(IslandDocument.self, from: data).scenarios == doc.scenarios)
        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "scenarios")
        #expect(try JSONDecoder().decode(IslandDocument.self, from: JSONSerialization.data(withJSONObject: object)).scenarios.isEmpty)
    }

    @Test("an island payload journaled before documents existed still decodes, with document nil")
    func legacyPayload() throws {
        let json = #"{"minimized":false,"islandType":"excalidraw"}"#
        let payload = try JSONDecoder().decode(CanvasObject.IslandPayload.self, from: Data(json.utf8))
        #expect(payload.document == nil)
        #expect(payload.scene == nil)
    }

    @Test("a document on an island survives the CanvasObject encode the journal uses")
    func onObject() throws {
        var payload = CanvasObject.IslandPayload(minimized: false, islandType: "openui")
        payload.document = IslandDocument(source: .activity(runID: UUID()))
        let object = CanvasObject(id: "working-1", kind: .island, frame: .init(x: 0, y: 0, width: 560, height: 420),
                                  label: "Working", author: .model, island: payload)
        let data = try JSONEncoder().encode(object)
        #expect(try JSONDecoder().decode(CanvasObject.self, from: data).island?.document?.status == .streaming)
    }
}
