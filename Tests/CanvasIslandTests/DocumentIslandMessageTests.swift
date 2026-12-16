import Foundation
import Testing
@testable import Base
@testable import Stage

@Suite("Document island messages")
struct DocumentIslandMessageTests {
    private func json(_ out: IslandOutbound) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(out)) as! [String: Any]
    }

    @Test("applyBlock encodes the contract's field names, with a null asset by default")
    func applyBlock() throws {
        let out = IslandOutbound.applyBlock(version: 4, block: EditableBlock(id: "b-1", kind: .list, markdown: "- a"),
                                            insertAfter: nil, byModel: true, mark: true)
        let object = try json(out)
        #expect(object["type"] as? String == "applyBlock")
        #expect(object["v"] as? Int == 1)
        #expect(object["blockID"] as? String == "b-1")
        #expect(object["kind"] as? String == "list")
        #expect(object["markdown"] as? String == "- a")
        #expect(object["by"] as? String == "model")
        #expect(object["insertAfter"] is NSNull)
        #expect(object["asset"] is NSNull)
    }

    @Test("applyBlock carries an image asset as path and data URL")
    func applyBlockAsset() throws {
        let out = IslandOutbound.applyBlock(version: 2, block: EditableBlock(id: "b-i", kind: .image, markdown: "![](/tmp/a.png)"),
                                            insertAfter: "b-1", byModel: false, mark: false,
                                            asset: DocumentAsset(path: "/tmp/a.png", dataURL: "data:image/jpeg;base64,AA=="))
        let asset = try #require(try json(out)["asset"] as? [String: String])
        #expect(asset == ["path": "/tmp/a.png", "dataURL": "data:image/jpeg;base64,AA=="])
    }

    @Test("setVersion tells the page its new base")
    func setVersion() throws {
        let object = try json(.setVersion(7))
        #expect(object["type"] as? String == "setVersion")
        #expect(object["v"] as? Int == 1)
        #expect(object["version"] as? Int == 7)
    }

    @Test("insertPending says caret or end")
    func insertPending() throws {
        let object = try json(.insertPending(pendingID: "p1", blockID: "b-1", text: "raw", atCaret: false))
        #expect(object["at"] as? String == "end")
    }

    @Test("docSaved decodes blocks, changed ids and reason")
    func docSaved() throws {
        let raw = #"{"type":"docSaved","v":1,"base":3,"blocks":[{"id":"b-1","kind":"paragraph","markdown":"x"}],"changed":["b-1"],"reason":"settled","pendingID":"p1"}"#
        let inbound = try JSONDecoder().decode(IslandInbound.self, from: Data(raw.utf8))
        #expect(inbound == .docSaved(base: 3, blocks: [EditableBlock(id: "b-1", kind: .paragraph, markdown: "x")],
                                     changed: ["b-1"], reason: .settled, pendingID: "p1"))
    }

    @Test("docCaret with empty selected text is a caret, not a highlight")
    func docCaret() throws {
        let raw = #"{"type":"docCaret","v":1,"blockID":"b-2","selectedText":""}"#
        #expect(try JSONDecoder().decode(IslandInbound.self, from: Data(raw.utf8)) == .docCaret(blockID: "b-2", selectedText: nil))
    }

    @Test("docImage, docAction, docEscape, docUndoBlock and docTyping decode")
    func others() throws {
        func decode(_ s: String) throws -> IslandInbound { try JSONDecoder().decode(IslandInbound.self, from: Data(s.utf8)) }
        #expect(try decode(#"{"type":"docAction","v":1,"action":"send"}"#) == .docAction("send"))
        #expect(try decode(#"{"type":"docEscape","v":1}"#) == .docEscape)
        #expect(try decode(#"{"type":"docUndoBlock","v":1,"blockID":"b-1"}"#) == .docUndoBlock(blockID: "b-1"))
        #expect(try decode(#"{"type":"docTyping","v":1,"blockID":"b-1"}"#) == .docTyping(blockID: "b-1"))
        #expect(try decode(#"{"type":"docImage","v":1,"afterBlockID":null,"filename":"a.png","mediaType":"image/png","base64":"AA=="}"#)
                == .docImage(afterBlockID: nil, filename: "a.png", mediaType: "image/png", base64: "AA=="))
    }
}
