import Foundation
import Testing
@testable import Base
@testable import Stage

// VOI-87 phase C, task S2 — the typed Swift↔island message codec.
//
// Golden element fixtures below are hand-crafted from the REAL
// `@excalidraw/excalidraw` element shape, not guessed. Field names verified
// against `@excalidraw/excalidraw@0.18.1` (the version pinned in
// `web/excalidraw-island/package.json`), installed via `npm ci` and read at:
//
//   web/excalidraw-island/node_modules/@excalidraw/excalidraw/dist/types/
//   excalidraw/element/types.d.ts
//
// specifically `_ExcalidrawElementBase` (the 26 fields every element shares,
// `customData` included), `ExcalidrawArrowElement` / `ExcalidrawLinearElement`
// (`points`, `startBinding`/`endBinding`, `startArrowhead`/`endArrowhead`),
// and `ExcalidrawElbowArrowElement` (`Merge<ExcalidrawArrowElement,
// {elbowed: true, startBinding/endBinding: FixedPointBinding,
// fixedSegments, startIsSpecial, endIsSpecial}>`, with `FixedPointBinding =
// Merge<PointBinding, {fixedPoint}>`).

// MARK: - Golden fixtures

/// A realistic `rectangle` element carrying `customData`, the shape a note
/// or region annotation would actually be written to the wire as.
private let rectangleElementJSON = """
{
  "id": "rect-1",
  "type": "rectangle",
  "x": 100,
  "y": 200,
  "width": 240,
  "height": 120,
  "strokeColor": "#1e1e1e",
  "backgroundColor": "#ffec99",
  "fillStyle": "solid",
  "strokeWidth": 2,
  "strokeStyle": "solid",
  "roundness": { "type": 3 },
  "roughness": 1,
  "opacity": 100,
  "angle": 0,
  "seed": 1968428334,
  "version": 12,
  "versionNonce": 402096634,
  "index": "a0",
  "isDeleted": false,
  "groupIds": [],
  "frameId": null,
  "boundElements": [ { "id": "text-1", "type": "text" } ],
  "updated": 1735689600000,
  "link": null,
  "locked": false,
  "customData": { "noteID": "note-42", "boardRegion": "north" }
}
"""

/// A realistic ELBOW `arrow` element — the fattest element shape the real
/// type declarations describe (`ExcalidrawElbowArrowElement`), bound at both
/// ends. This single fixture doubles as both the "bindings extracted" and
/// the "fat element, unknown keys ignored" fixture: counting its top-level
/// keys against `_ExcalidrawElementBase` (26) + `type` (1) +
/// `ExcalidrawLinearElement` (6: points, lastCommittedPoint, startBinding,
/// endBinding, startArrowhead, endArrowhead) + `elbowed` (1) +
/// `ExcalidrawElbowArrowElement`'s three additions (fixedSegments,
/// startIsSpecial, endIsSpecial) = 37 top-level keys. `IslandElement`
/// recognizes only 8 of them (id, type, x, y, width, height, startBinding,
/// endBinding as containers) — the top-level `startBinding`/`endBinding`
/// keys ARE consumed, but their nested `focus`/`gap`/`fixedPoint` fields
/// (3 each, `elementId` is the only one kept) are themselves ignored. Total
/// ignored keys: (37 - 8) top-level + 6 nested = 35, comfortably past the
/// spec's 30+ bar.
private let arrowElementJSON = """
{
  "id": "arrow-1",
  "type": "arrow",
  "x": 50,
  "y": 60,
  "width": 300,
  "height": 10,
  "strokeColor": "#1e1e1e",
  "backgroundColor": "transparent",
  "fillStyle": "solid",
  "strokeWidth": 2,
  "strokeStyle": "solid",
  "roundness": null,
  "roughness": 1,
  "opacity": 100,
  "angle": 0,
  "seed": 552013874,
  "version": 5,
  "versionNonce": 991827364,
  "index": "a1",
  "isDeleted": false,
  "groupIds": [],
  "frameId": null,
  "boundElements": null,
  "updated": 1735689601000,
  "link": null,
  "locked": false,
  "points": [[0, 0], [150, 0], [150, 10], [300, 10]],
  "lastCommittedPoint": null,
  "startBinding": { "elementId": "rect-1", "focus": 0.1, "gap": 4, "fixedPoint": [0.5, 1.0] },
  "endBinding": { "elementId": "rect-2", "focus": -0.2, "gap": 6, "fixedPoint": [0.5, 0.0] },
  "startArrowhead": null,
  "endArrowhead": "arrow",
  "elbowed": true,
  "fixedSegments": null,
  "startIsSpecial": null,
  "endIsSpecial": null
}
"""

// MARK: - Helpers

private func decoded<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
    try JSONDecoder().decode(T.self, from: Data(json.utf8))
}

/// Decodes two JSON documents to `NSDictionary` and compares them for
/// equality irrespective of key order — the "decode-and-compare" golden
/// check the spec asks for, rather than a brittle byte-for-byte string
/// match.
private func jsonEqual(_ lhs: Data, _ rhsJSON: String) throws -> Bool {
    let a = try JSONSerialization.jsonObject(with: lhs) as? NSDictionary
    let b = try JSONSerialization.jsonObject(with: Data(rhsJSON.utf8)) as? NSDictionary
    return a == b
}

// MARK: - Tests

@Suite("IslandMessage")
struct IslandMessageTests {

    // MARK: IslandOutbound → golden JSON

    @Test("updateScene encodes to {v:1, type:updateScene, elementsJSON}")
    func outboundUpdateSceneEncodesGolden() throws {
        let message = IslandOutbound.updateScene(elementsJSON: "[{\"id\":\"rect-1\"}]")
        let data = try JSONEncoder().encode(message)
        let golden = #"""
        { "v": 1, "type": "updateScene", "elementsJSON": "[{\"id\":\"rect-1\"}]" }
        """#
        #expect(try jsonEqual(data, golden))
    }

    @Test("exportSnapshot encodes to {v:1, type:exportSnapshot, requestID}")
    func outboundExportSnapshotEncodesGolden() throws {
        let message = IslandOutbound.exportSnapshot(requestID: "req-1")
        let data = try JSONEncoder().encode(message)
        let golden = #"{ "v": 1, "type": "exportSnapshot", "requestID": "req-1" }"#
        #expect(try jsonEqual(data, golden))
    }

    @Test("setTheme encodes to {v:1, type:setTheme, dark}")
    func outboundSetThemeEncodesGolden() throws {
        let message = IslandOutbound.setTheme(dark: true)
        let data = try JSONEncoder().encode(message)
        let golden = #"{ "v": 1, "type": "setTheme", "dark": true }"#
        #expect(try jsonEqual(data, golden))
    }

    @Test("setFrame encodes to {v:1, type:setFrame, statementID, index}")
    func outboundSetFrameEncodesGolden() throws {
        let message = IslandOutbound.setFrame(statementID: "play", index: 3)
        let data = try JSONEncoder().encode(message)
        let golden = #"{ "v": 1, "type": "setFrame", "statementID": "play", "index": 3 }"#
        #expect(try jsonEqual(data, golden))
    }

    @Test("holdLoop encodes to {v:1, type:holdLoop, statementID}")
    func outboundHoldLoopEncodesGolden() throws {
        let message = IslandOutbound.holdLoop(statementID: "play")
        let data = try JSONEncoder().encode(message)
        let golden = #"{ "v": 1, "type": "holdLoop", "statementID": "play" }"#
        #expect(try jsonEqual(data, golden))
    }

    @Test("setFrame and holdLoop round-trip through decode")
    func outboundLoopControlRoundTrips() throws {
        let frame = IslandOutbound.setFrame(statementID: "play", index: 3)
        let hold = IslandOutbound.holdLoop(statementID: "play")
        #expect(try JSONDecoder().decode(IslandOutbound.self, from: JSONEncoder().encode(frame)) == frame)
        #expect(try JSONDecoder().decode(IslandOutbound.self, from: JSONEncoder().encode(hold)) == hold)
    }

    // MARK: IslandInbound.change — matches main.jsx exactly, bindings extracted

    @Test("change with two elements decodes; the arrow's startBinding/endBinding extract to element ids")
    func inboundChangeDecodesTwoElementsWithBindingsExtracted() throws {
        let json = """
        { "type": "change", "elements": [\(rectangleElementJSON), \(arrowElementJSON)], "appStateVersion": 7 }
        """
        let message = try decoded(IslandInbound.self, json)

        guard case .change(let elements, let appStateVersion, _, _) = message else {
            Issue.record("expected .change, got \(message)")
            return
        }
        #expect(appStateVersion == 7)
        #expect(elements.count == 2)

        let rect = elements[0]
        #expect(rect.id == "rect-1")
        #expect(rect.type == "rectangle")
        #expect(rect.x == 100)
        #expect(rect.y == 200)
        #expect(rect.width == 240)
        #expect(rect.height == 120)
        #expect(rect.customData == ["noteID": "note-42", "boardRegion": "north"])
        #expect(rect.startBindingElementID == nil)
        #expect(rect.endBindingElementID == nil)

        let arrow = elements[1]
        #expect(arrow.id == "arrow-1")
        #expect(arrow.type == "arrow")
        #expect(arrow.startBindingElementID == "rect-1", "startBinding.elementId must be pulled out of the nested object")
        #expect(arrow.endBindingElementID == "rect-2", "endBinding.elementId must be pulled out of the nested object")
    }

    @Test("main.jsx's exact postToHost shape ({type, elements, appStateVersion}, no v tag) decodes")
    func inboundChangeMatchesMainJSXExactly() throws {
        // Mirrors main.jsx's `flush`: `postToHost({ type: "change", elements,
        // appStateVersion: appStateVersion.current })` — no `v` key anywhere.
        let json = """
        { "type": "change", "elements": [\(rectangleElementJSON)], "appStateVersion": 1 }
        """
        let message = try decoded(IslandInbound.self, json)
        guard case .change(_, let appStateVersion, _, _) = message else {
            Issue.record("expected .change")
            return
        }
        #expect(appStateVersion == 1)
    }

    // MARK: fat element — unknown keys ignored

    @Test("a fat element with 30+ unknown keys still decodes to the thin struct")
    func fatElementIgnoresUnknownKeys() throws {
        let element = try decoded(IslandElement.self, arrowElementJSON)

        // Only the fields IslandElement actually declares come through.
        #expect(element.id == "arrow-1")
        #expect(element.type == "arrow")
        #expect(element.x == 50)
        #expect(element.y == 60)
        #expect(element.width == 300)
        #expect(element.height == 10)
        #expect(element.text == nil, "arrows carry no text field on the real element")
        #expect(element.customData == nil, "this fixture never sets customData")
        #expect(element.containerId == nil, "containerId only exists on text elements")
        #expect(element.startBindingElementID == "rect-1")
        #expect(element.endBindingElementID == "rect-2")
        // Never throws despite strokeColor, roughness, seed, version,
        // versionNonce, index, groupIds, boundElements, updated, link,
        // locked, points, lastCommittedPoint, startArrowhead, endArrowhead,
        // elbowed, fixedSegments, startIsSpecial, endIsSpecial, and the
        // ignored focus/gap/fixedPoint inside both bindings — 35 keys total,
        // per this file's fixture doc comment above.
    }

    // MARK: unknown message type — decodes to .unknown, never throws

    @Test("an unrecognized type decodes to .unknown carrying the type string and the raw message, not a throw")
    func unknownMessageTypeDecodesToUnknownNotThrow() throws {
        let json = #"{ "type": "ping", "nonce": 42, "note": "future protocol" }"#
        let message = try decoded(IslandInbound.self, json)

        guard case .unknown(let type, let raw) = message else {
            Issue.record("expected .unknown, got \(message)")
            return
        }
        #expect(type == "ping")
        #expect(try jsonEqual(raw, json))
    }

    @Test("a page newer than this build (an extra never-seen type) still decodes without throwing")
    func forwardCompatibleUnknownTypeNeverThrows() throws {
        // Simulates a future page build sending a message type this Swift
        // codec predates — the whole point of `.unknown`.
        let json = #"{ "type": "cursorMoved", "x": 12.5, "y": 8, "userId": "abc" }"#
        #expect(throws: Never.self) {
            _ = try decoded(IslandInbound.self, json)
        }
    }

    // MARK: snapshot round-trip

    @Test("snapshot round-trips through encode/decode, requestID present")
    func snapshotRoundTripWithRequestID() throws {
        let original = IslandInbound.snapshot(requestID: "req-9", dataURL: "data:image/png;base64,AAAA")
        let data = try JSONEncoder().encode(original)
        let decodedBack = try JSONDecoder().decode(IslandInbound.self, from: data)
        #expect(decodedBack == original)
    }

    @Test("snapshot round-trips through encode/decode, requestID absent")
    func snapshotRoundTripWithoutRequestID() throws {
        let original = IslandInbound.snapshot(requestID: nil, dataURL: "data:image/png;base64,BBBB")
        let data = try JSONEncoder().encode(original)
        let decodedBack = try JSONDecoder().decode(IslandInbound.self, from: data)
        #expect(decodedBack == original)
    }

    // MARK: debug (VOI-43) — the page's own account of what updateScene did

    @Test("a debug message from the page decodes to .debug carrying its text")
    func debugMessageDecodes() throws {
        let json = """
        { "type": "debug", "text": "applied 46 elements; scene now 30 non-deleted; appState scroll=(0,0) zoom=1; viewport 765x566" }
        """
        let message = try decoded(IslandInbound.self, json)
        guard case .debug(let text) = message else {
            Issue.record("expected .debug, got \(message)")
            return
        }
        #expect(text == "applied 46 elements; scene now 30 non-deleted; appState scroll=(0,0) zoom=1; viewport 765x566")
    }

    @Test("debug round-trips through encode/decode")
    func debugRoundTrips() throws {
        let original = IslandInbound.debug(text: "applied 3 elements; scene now 3 non-deleted")
        let data = try JSONEncoder().encode(original)
        let decodedBack = try JSONDecoder().decode(IslandInbound.self, from: data)
        #expect(decodedBack == original)
    }

    // MARK: - The document island's three messages (VOI-28)

    @Test("setDocument encodes with v, type, text, streaming")
    func setDocumentEncodes() throws {
        let data = try JSONEncoder().encode(IslandOutbound.setDocument(text: "root = Card([])", streaming: true))
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["type"] as? String == "setDocument")
        #expect(object["text"] as? String == "root = Card([])")
        #expect(object["streaming"] as? Bool == true)
        #expect(object["v"] as? Int == 1)
    }

    @Test("scenario inbound and outbound messages round-trip their exact document identity")
    func scenarioMessagesRoundTrip() throws {
        let inbound: IslandInbound = .scenarioChanged(statementID: "loan", schemaKey: "{\"fn\":\"pay\"}", values: ["rate": 0.05], documentText: "root = Card([])")
        #expect(try JSONDecoder().decode(IslandInbound.self, from: JSONEncoder().encode(inbound)) == inbound)
        let outbound: IslandOutbound = .setScenarioValues(states: [.init(statementID: "loan", schemaKey: "k", values: ["rate": 0.05])])
        #expect(try JSONDecoder().decode(IslandOutbound.self, from: JSONEncoder().encode(outbound)) == outbound)
    }

    @Test("action and documentError decode from the page's wire shape")
    func documentInbound() throws {
        let action = try JSONDecoder().decode(IslandInbound.self, from: Data(#"{"type":"action","actionType":"ToAssistant","params":"{\"message\":\"why:s1\"}","message":"why:s1"}"#.utf8))
        #expect(action == .action(actionType: "ToAssistant", paramsJSON: #"{"message":"why:s1"}"#, message: "why:s1"))
        let error = try JSONDecoder().decode(IslandInbound.self, from: Data(#"{"type":"documentError","errors":["line 3: unknown component"]}"#.utf8))
        #expect(error == .documentError(errors: ["line 3: unknown component"]))
    }

    // MARK: - Selection, from both islands (VOI-54, VOI-44)

    /// Both pages spell it `type: "selection"` (`web/openui-island/
    /// CONTRACT.md` §9). The payload is what tells them apart: the sketch
    /// sends `ids`, a document island sends `blockID` and `text`.
    @Test("both selection shapes decode from the same type")
    func selectionDecodesFromBothIslands() throws {
        let document = try JSONDecoder().decode(
            IslandInbound.self,
            from: Data(#"{"type":"selection","blockID":"p1","text":"the selected text"}"#.utf8)
        )
        #expect(document == .selection(blockID: "p1", text: "the selected text"))

        let sketch = try JSONDecoder().decode(
            IslandInbound.self, from: Data(#"{"type":"selection","ids":["n1","n2"]}"#.utf8)
        )
        #expect(sketch == .sketchSelection(ids: ["n1", "n2"]))
    }

    /// The two "nothing is selected any more" shapes. A collapsed selection
    /// in a document island is reported as `blockID: null` outright, and an
    /// empty `ids` is still the sketch talking — not a document island that
    /// happens to name no block.
    @Test("a collapsed document selection and an empty sketch selection each decode as their own island")
    func emptySelectionsKeepTheirIsland() throws {
        let collapsed = try JSONDecoder().decode(
            IslandInbound.self, from: Data(#"{"type":"selection","blockID":null,"text":null}"#.utf8)
        )
        #expect(collapsed == .selection(blockID: nil, text: nil))

        let noneSelected = try JSONDecoder().decode(
            IslandInbound.self, from: Data(#"{"type":"selection","ids":[]}"#.utf8)
        )
        #expect(noneSelected == .sketchSelection(ids: []))
    }

    @Test("both selection shapes round-trip through encode/decode")
    func selectionRoundTrips() throws {
        let originals: [IslandInbound] = [
            .selection(blockID: "p1", text: "why"),
            .selection(blockID: nil, text: nil),
            .sketchSelection(ids: ["n1"]),
            .sketchSelection(ids: []),
        ]
        for original in originals {
            let data = try JSONEncoder().encode(original)
            #expect(try JSONDecoder().decode(IslandInbound.self, from: data) == original)
        }
    }

    /// The quarantine lane is untouched by the new type: a message this
    /// build does not model still decodes instead of throwing.
    @Test("an unknown type is still quarantined, not read as a selection")
    func unknownTypeStillQuarantined() throws {
        let message = try JSONDecoder().decode(
            IslandInbound.self, from: Data(#"{"type":"nonesuch","ids":["n1"]}"#.utf8)
        )
        guard case .unknown(let type, _) = message else {
            Issue.record("expected .unknown, got \(message)")
            return
        }
        #expect(type == "nonesuch")
    }
}

// MARK: - The scene fields (VOI-43)

@Suite("IslandMessage — the stored scene crosses both directions")
struct IslandMessageSceneTests {

    @Test("updateScene carries an appState when one is given, and omits the key when not")
    func updateSceneCarriesAppState() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]

        let withViewport = IslandOutbound.updateScene(
            elementsJSON: "[]",
            appState: IslandScene.AppState(scrollX: -12, scrollY: 4, zoom: 2)
        )
        let object = try #require(try JSONSerialization.jsonObject(
            with: try encoder.encode(withViewport)) as? [String: Any])
        #expect(object["type"] as? String == "updateScene")
        let appState = try #require(object["appState"] as? [String: Any])
        #expect(appState["scrollX"] as? Double == -12)
        #expect(appState["zoom"] as? Double == 2)

        // The one-argument spelling still exists and still says nothing
        // about the viewport.
        let bare = IslandOutbound.updateScene(elementsJSON: "[]")
        let bareObject = try #require(try JSONSerialization.jsonObject(
            with: try encoder.encode(bare)) as? [String: Any])
        #expect(bareObject["appState"] == nil)
        #expect(bare == .updateScene(elementsJSON: "[]", appState: nil))
    }

    /// VOI-229 S6: the dead `focusIDs` is gone from the push; an old
    /// payload that still carries it decodes, the key ignored.
    @Test("updateScene carries no focusIDs, and a payload with focusIDs still decodes")
    func updateSceneHasNoFocusIDs() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let message = IslandOutbound.updateScene(elementsJSON: "[]", appState: nil)
        let object = try #require(try JSONSerialization.jsonObject(
            with: try encoder.encode(message)) as? [String: Any])
        #expect(object["focusIDs"] == nil)
        #expect(Set(object.keys) == ["v", "type", "elementsJSON"])

        let old = #"{"v":1,"type":"updateScene","elementsJSON":"[]","focusIDs":["a","b"]}"#
        #expect(try JSONDecoder().decode(IslandOutbound.self, from: Data(old.utf8)) == message)
    }

    /// VOI-229 S6: a whiteboard cue's glow is kept until the reply ends; the
    /// page reads `keep: true` and nothing else as keeping.
    @Test("show and showMany carry keep only when true; clearShow is its own message")
    func showKeepAndClearShow() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func object(_ message: IslandOutbound) throws -> [String: Any] {
            try #require(try JSONSerialization.jsonObject(with: try encoder.encode(message)) as? [String: Any])
        }
        let kept = IslandOutbound.show(blockID: "c", emphasis: .highlight, keep: true)
        #expect(try object(kept)["keep"] as? Bool == true)
        #expect(try object(.show(blockID: "c", emphasis: .highlight))["keep"] == nil)
        let many = IslandOutbound.showMany(blockIDs: ["c", "d"], emphasis: .highlight, keep: true)
        #expect(try object(many)["keep"] as? Bool == true)
        #expect(try object(many)["blockIDs"] as? [String] == ["c", "d"])
        #expect(try object(.showMany(blockIDs: ["c"], emphasis: .pulse))["keep"] == nil)
        for message in [kept, many, IslandOutbound.clearShow] {
            #expect(try JSONDecoder().decode(IslandOutbound.self, from: try encoder.encode(message)) == message)
        }
        let clear = try object(.clearShow)
        #expect(clear["type"] as? String == "clearShow")
        #expect(Set(clear.keys) == ["v", "type"])
    }

    @Test("the page calls for show, showMany and clearShow: keep spelled only when true")
    func showPageCalls() {
        #expect(IslandOutbound.show(blockID: "c", emphasis: .highlight, keep: true).pageScript(literal: { "\"\($0)\"" })
            == "window.islandAPI.show?.({ blockID: \"c\", emphasis: \"highlight\", keep: true });")
        #expect(IslandOutbound.show(blockID: "c", emphasis: .pulse).pageScript(literal: { "\"\($0)\"" })
            == "window.islandAPI.show?.({ blockID: \"c\", emphasis: \"pulse\" });")
        #expect(IslandOutbound.showMany(blockIDs: ["c", "d"], emphasis: .none, keep: true)
            .pageScript(literal: { "\"\($0)\"" })
            == "window.islandAPI.show?.({ blockIDs: [\"c\",\"d\"], emphasis: \"none\", keep: true });")
        #expect(IslandOutbound.showMany(blockIDs: ["c"], emphasis: .highlight).pageScript(literal: { "\"\($0)\"" })
            == "window.islandAPI.show?.({ blockIDs: [\"c\"], emphasis: \"highlight\" });")
        #expect(IslandOutbound.clearShow.pageScript(literal: { "\"\($0)\"" }) == "window.islandAPI.clearShow?.();")
        #expect(IslandOutbound.show(blockID: "c", emphasis: .highlight).pageScript(literal: { _ in nil }) == nil,
                "an id that will not encode sends nothing")
        #expect(IslandOutbound.updateScene(elementsJSON: "[]").pageScript(literal: { "\"\($0)\"" }) == nil)
    }

    /// The NaN-scroll bug (owner's hand-run 2026-09-03): once Excalidraw's
    /// scroll went non-finite, the sanitiser turned it into `null` and this
    /// decode THREW — so every later change, including the user's own
    /// drawing, was dropped. A broken viewport must cost the viewport, not
    /// the change.
    @Test("a change whose appState is null-valued still decodes, with no appState")
    func aNullViewportCostsOnlyTheViewport() throws {
        let json = """
        {"type":"change","elements":[{"id":"a","type":"rectangle","x":1,"y":2,"width":3,"height":4}],
         "appStateVersion":9,
         "appState":{"scrollX":null,"scrollY":null,"zoom":0.25}}
        """
        let message = try JSONDecoder().decode(IslandInbound.self, from: Data(json.utf8))
        guard case let .change(elements, version, appState, elementsJSON) = message else {
            Issue.record("expected a change, got \(message)"); return
        }
        #expect(elements.map(\.id) == ["a"])
        #expect(version == 9)
        #expect(appState == nil)
        #expect(elementsJSON?.contains("\"id\":\"a\"") == true)
    }

    @Test("a zero or negative zoom is refused, and the rest of the change survives")
    func aZeroZoomIsRefused() throws {
        let json = """
        {"type":"change","elements":[],"appState":{"scrollX":1,"scrollY":2,"zoom":0}}
        """
        let message = try JSONDecoder().decode(IslandInbound.self, from: Data(json.utf8))
        guard case let .change(_, _, appState, _) = message else {
            Issue.record("expected a change"); return
        }
        #expect(appState == nil)
    }

    @Test("a complete, finite appState still decodes")
    func aFiniteViewportStillDecodes() throws {
        let json = """
        {"type":"change","elements":[],"appState":{"scrollX":1.5,"scrollY":-2,"zoom":0.25}}
        """
        let message = try JSONDecoder().decode(IslandInbound.self, from: Data(json.utf8))
        guard case let .change(_, _, appState, _) = message else {
            Issue.record("expected a change"); return
        }
        #expect(appState == IslandScene.AppState(scrollX: 1.5, scrollY: -2, zoom: 0.25))
    }

    @Test("updateScene round-trips its appState")
    func updateSceneRoundTrips() throws {
        let message = IslandOutbound.updateScene(
            elementsJSON: #"[{"id":"a"}]"#,
            appState: IslandScene.AppState(scrollX: 1, scrollY: 2, zoom: 0.5)
        )
        let back = try JSONDecoder().decode(IslandOutbound.self, from: try JSONEncoder().encode(message))
        #expect(back == message)
    }

    /// The page's own shape after VOI-43: `flush` now sends `appState`
    /// alongside `elements`, with `zoom` already flattened out of
    /// Excalidraw's `{ value }` wrapper.
    @Test("a change carrying appState decodes it, and keeps the elements array verbatim")
    func changeCarriesAppStateAndVerbatimElements() throws {
        let json = """
        {"type":"change","appStateVersion":3,
         "appState":{"scrollX":-120.5,"scrollY":44,"zoom":1.5},
         "elements":[{"id":"draw-1","type":"freedraw","x":0,"y":0,"width":4,"height":4,
                      "points":[[0,0],[4,4]],"strokeColor":"#1e1e1e"}]}
        """
        let message = try JSONDecoder().decode(IslandInbound.self, from: Data(json.utf8))
        guard case let .change(elements, version, appState, elementsJSON) = message else {
            Issue.record("expected .change, got \(message)")
            return
        }
        #expect(version == 3)
        #expect(appState == IslandScene.AppState(scrollX: -120.5, scrollY: 44, zoom: 1.5))
        #expect(elements.count == 1)

        // The verbatim capture keeps everything `IslandElement` drops —
        // without it, a freehand stroke would be persisted as an empty box.
        let raw = try #require(elementsJSON)
        let array = try #require(try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [[String: Any]])
        #expect(array[0]["points"] != nil)
        #expect(array[0]["strokeColor"] as? String == "#1e1e1e")
    }

    /// A page older than VOI-43 (or any Swift-side synthesiser) sends no
    /// `appState`. The batch must still ingest.
    @Test("a change with no appState still decodes")
    func changeWithoutAppStateStillDecodes() throws {
        let json = """
        {"type":"change","appStateVersion":1,
         "elements":[{"id":"r","type":"rectangle","x":0,"y":0,"width":1,"height":1}]}
        """
        let message = try JSONDecoder().decode(IslandInbound.self, from: Data(json.utf8))
        guard case let .change(_, _, appState, elementsJSON) = message else {
            Issue.record("expected .change")
            return
        }
        #expect(appState == nil)
        #expect(elementsJSON != nil, "the verbatim capture does not depend on appState")
    }
}
