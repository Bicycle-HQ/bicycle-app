import Foundation
import Testing
@testable import Base

// VOI-27 A1: `CanvasObject` is the one value type for everything on the
// phase-C canvas — nodes, edges, groups, notes, text, islands. It is written
// and read by two different processes (the app and whatever agent-side tool
// eventually edits the canvas JSON directly), so its wire shape is load
// bearing: a kind string the app does not yet recognise must still round
// trip rather than corrupt the object it is attached to.

@Suite("CanvasObject — the typed vocabulary of the phase-C canvas")
struct CanvasObjectTests {

    static func decode(_ json: String) throws -> CanvasObject {
        try JSONDecoder().decode(CanvasObject.self, from: Data(json.utf8))
    }

    static func roundTrip(_ object: CanvasObject) throws -> CanvasObject {
        let data = try JSONEncoder().encode(object)
        return try JSONDecoder().decode(CanvasObject.self, from: data)
    }

    // MARK: - Round trip, one per kind

    @Test("a node round trips through JSON unchanged")
    func nodeRoundTrips() throws {
        let object = CanvasObject(
            id: "n1", kind: .node, frame: BoardRect(x: 1, y: 2, width: 3, height: 4),
            label: "a node", style: CanvasObject.Style(fill: "model", stroke: "good", text: nil),
            revision: 1, author: .model, parentID: nil
        )
        #expect(try Self.roundTrip(object) == object)
    }

    @Test("a group round trips through JSON unchanged")
    func groupRoundTrips() throws {
        let object = CanvasObject(
            id: "g1", kind: .group, frame: BoardRect(x: 0, y: 0, width: 100, height: 50),
            label: nil, style: CanvasObject.Style(), revision: 0, author: .user, parentID: nil
        )
        #expect(try Self.roundTrip(object) == object)
    }

    @Test("a note round trips through JSON unchanged")
    func noteRoundTrips() throws {
        let object = CanvasObject(
            id: "note1", kind: .note, frame: BoardRect(x: 5, y: 5, width: 20, height: 20),
            label: "sticky", style: CanvasObject.Style(fill: "user"), revision: 3, author: .user,
            parentID: "g1"
        )
        #expect(try Self.roundTrip(object) == object)
    }

    @Test("a text object round trips through JSON unchanged")
    func textRoundTrips() throws {
        let object = CanvasObject(
            id: "t1", kind: .text, frame: BoardRect(x: -10, y: -10, width: 200, height: 30),
            label: "some text", style: CanvasObject.Style(text: "good"), revision: 1, author: .model,
            parentID: nil
        )
        #expect(try Self.roundTrip(object) == object)
    }

    @Test("an edge round trips through JSON unchanged, including from/to/edgeLabel")
    func edgeRoundTrips() throws {
        let object = CanvasObject(
            id: "e1", kind: .edge, frame: BoardRect(x: 0, y: 0, width: 0, height: 0),
            label: nil, style: CanvasObject.Style(stroke: "model"), revision: 2, author: .model,
            parentID: nil, edge: CanvasObject.EdgePayload(from: "n1", to: "n2", edgeLabel: "depends on")
        )
        let decoded = try Self.roundTrip(object)
        #expect(decoded == object)
        #expect(decoded.edge?.from == "n1")
        #expect(decoded.edge?.to == "n2")
        #expect(decoded.edge?.edgeLabel == "depends on")
    }

    @Test("an edge with no edgeLabel round trips with edgeLabel nil")
    func edgeWithoutLabelRoundTrips() throws {
        let object = CanvasObject(
            id: "e2", kind: .edge, frame: .zero, label: nil, style: CanvasObject.Style(),
            revision: 0, author: .user, parentID: nil,
            edge: CanvasObject.EdgePayload(from: "a", to: "b", edgeLabel: nil)
        )
        let decoded = try Self.roundTrip(object)
        #expect(decoded == object)
        #expect(decoded.edge?.edgeLabel == nil)
    }

    @Test("an island round trips through JSON unchanged, including minimized/islandType")
    func islandRoundTrips() throws {
        let object = CanvasObject(
            id: "isl1", kind: .island, frame: BoardRect(x: 10, y: 20, width: 300, height: 400),
            label: "excalidraw board", style: CanvasObject.Style(fill: "good"), revision: 5,
            author: .user, parentID: nil,
            island: CanvasObject.IslandPayload(minimized: false, islandType: "excalidraw")
        )
        let decoded = try Self.roundTrip(object)
        #expect(decoded == object)
        #expect(decoded.island?.minimized == false)
        #expect(decoded.island?.islandType == "excalidraw")
    }

    @Test("a minimized island round trips with minimized true")
    func minimizedIslandRoundTrips() throws {
        let object = CanvasObject(
            id: "isl2", kind: .island, frame: BoardRect(x: 0, y: 0, width: 50, height: 50),
            label: nil, style: CanvasObject.Style(), revision: 1, author: .model, parentID: nil,
            island: CanvasObject.IslandPayload(minimized: true, islandType: "excalidraw")
        )
        let decoded = try Self.roundTrip(object)
        #expect(decoded.island?.minimized == true)
    }

    // MARK: - The quarantine case

    @Test("an unrecognised kind string decodes to .unknown rather than throwing")
    func unknownKindDecodesToQuarantine() throws {
        let json = """
        {
            "id": "x1",
            "kind": "sticky_note_v2",
            "x": 0, "y": 0, "width": 10, "height": 10,
            "style": {},
            "revision": 0,
            "author": "user"
        }
        """
        let object = try Self.decode(json)
        #expect(object.kind == .unknown(raw: "sticky_note_v2"))
    }

    @Test("a quarantined object re-encodes preserving the original raw kind string")
    func unknownKindReencodesLosslessly() throws {
        let json = """
        {
            "id": "x2",
            "kind": "future_kind_nobody_has_written_yet",
            "x": 1, "y": 2, "width": 3, "height": 4,
            "label": "mystery",
            "style": {},
            "revision": 7,
            "author": "model"
        }
        """
        let original = try Self.decode(json)
        let roundTripped = try Self.roundTrip(original)
        #expect(roundTripped == original)
        #expect(roundTripped.kind == .unknown(raw: "future_kind_nobody_has_written_yet"))

        // The raw string must actually appear in the re-encoded bytes, not
        // merely compare equal in memory — this is what "re-encode
        // losslessly" is testing for.
        let reencoded = try JSONEncoder().encode(original)
        let reencodedJSON = try #require(String(data: reencoded, encoding: .utf8))
        #expect(reencodedJSON.contains("future_kind_nobody_has_written_yet"))
    }

    @Test("every known kind string decodes to its named case, not to .unknown")
    func knownKindStringsAreNotQuarantined() throws {
        let cases: [(String, CanvasObject.Kind)] = [
            ("node", .node), ("edge", .edge), ("group", .group),
            ("note", .note), ("text", .text), ("island", .island),
        ]
        for (raw, expected) in cases {
            let json = """
            {
                "id": "k",
                "kind": "\(raw)",
                "x": 0, "y": 0, "width": 1, "height": 1,
                "style": {},
                "revision": 0,
                "author": "user"
            }
            """
            let object = try Self.decode(json)
            #expect(object.kind == expected, "kind string \"\(raw)\" must decode to \(expected), not quarantine")
        }
    }

    // MARK: - Equality

    @Test("two objects with identical fields are equal")
    func equalObjectsCompareEqual() {
        let a = CanvasObject(
            id: "n1", kind: .node, frame: BoardRect(x: 1, y: 2, width: 3, height: 4),
            label: "a node", style: CanvasObject.Style(fill: "model"), revision: 1, author: .model,
            parentID: nil
        )
        let b = CanvasObject(
            id: "n1", kind: .node, frame: BoardRect(x: 1, y: 2, width: 3, height: 4),
            label: "a node", style: CanvasObject.Style(fill: "model"), revision: 1, author: .model,
            parentID: nil
        )
        #expect(a == b)
    }

    @Test("objects differing only in revision are not equal")
    func differingRevisionNotEqual() {
        let a = CanvasObject(
            id: "n1", kind: .node, frame: .zero, label: nil, style: CanvasObject.Style(),
            revision: 1, author: .model, parentID: nil
        )
        let b = CanvasObject(
            id: "n1", kind: .node, frame: .zero, label: nil, style: CanvasObject.Style(),
            revision: 2, author: .model, parentID: nil
        )
        #expect(a != b)
    }

    @Test("objects differing only in kind are not equal, including two quarantined kinds with different raw values")
    func differingKindNotEqual() {
        let unknownA = CanvasObject(
            id: "x", kind: .unknown(raw: "foo"), frame: .zero, label: nil,
            style: CanvasObject.Style(), revision: 0, author: .user, parentID: nil
        )
        let unknownB = CanvasObject(
            id: "x", kind: .unknown(raw: "bar"), frame: .zero, label: nil,
            style: CanvasObject.Style(), revision: 0, author: .user, parentID: nil
        )
        #expect(unknownA != unknownB)
        #expect(CanvasObject.Kind.unknown(raw: "foo") == CanvasObject.Kind.unknown(raw: "foo"))
    }

    // MARK: - Frame wire shape

    @Test("frame codes as a flat {x, y, width, height} object, not BoardRect's nested origin/size")
    func frameCodesFlat() throws {
        let object = CanvasObject(
            id: "n1", kind: .node, frame: BoardRect(x: 10, y: 20, width: 30, height: 40),
            label: nil, style: CanvasObject.Style(), revision: 0, author: .user, parentID: nil
        )
        let data = try JSONEncoder().encode(object)
        let raw = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(raw["x"] as? Double == 10)
        #expect(raw["y"] as? Double == 20)
        #expect(raw["width"] as? Double == 30)
        #expect(raw["height"] as? Double == 40)
        #expect(raw["frame"] == nil, "frame must not be nested under its own key")
    }

    @Test("a hand-written flat frame JSON decodes into the matching BoardRect")
    func flatFrameJSONDecodes() throws {
        let json = """
        {
            "id": "n1",
            "kind": "node",
            "x": 5, "y": 6, "width": 7, "height": 8,
            "style": {},
            "revision": 0,
            "author": "user"
        }
        """
        let object = try Self.decode(json)
        #expect(object.frame == BoardRect(x: 5, y: 6, width: 7, height: 8))
    }

    // MARK: - Style carries token names, never hex

    @Test("style round trips its token-name strings, not colors")
    func styleRoundTripsTokenNames() throws {
        let object = CanvasObject(
            id: "n1", kind: .node, frame: .zero, label: nil,
            style: CanvasObject.Style(fill: "model", stroke: "user", text: "good"),
            revision: 0, author: .user, parentID: nil
        )
        let decoded = try Self.roundTrip(object)
        #expect(decoded.style.fill == "model")
        #expect(decoded.style.stroke == "user")
        #expect(decoded.style.text == "good")
    }

    // MARK: - Author

    @Test("author round trips both cases")
    func authorRoundTrips() throws {
        let user = CanvasObject(
            id: "a", kind: .node, frame: .zero, label: nil, style: CanvasObject.Style(),
            revision: 0, author: .user, parentID: nil
        )
        let model = CanvasObject(
            id: "b", kind: .node, frame: .zero, label: nil, style: CanvasObject.Style(),
            revision: 0, author: .model, parentID: nil
        )
        #expect(try Self.roundTrip(user).author == .user)
        #expect(try Self.roundTrip(model).author == .model)
    }

    // MARK: - parentID

    @Test("parentID round trips when present and when nil")
    func parentIDRoundTrips() throws {
        let withParent = CanvasObject(
            id: "c", kind: .node, frame: .zero, label: nil, style: CanvasObject.Style(),
            revision: 0, author: .user, parentID: "group-1"
        )
        let withoutParent = CanvasObject(
            id: "d", kind: .node, frame: .zero, label: nil, style: CanvasObject.Style(),
            revision: 0, author: .user, parentID: nil
        )
        #expect(try Self.roundTrip(withParent).parentID == "group-1")
        #expect(try Self.roundTrip(withoutParent).parentID == nil)
    }
}

// MARK: - The stored island scene (VOI-43)

@Suite("CanvasObject.IslandPayload.scene")
struct CanvasObjectIslandSceneTests {

    /// The compatibility guarantee: an island journaled before `scene`
    /// existed still decodes. Every board on disk today is one of these.
    @Test("island JSON written before `scene` existed still decodes")
    func oldIslandJSONWithoutSceneDecodes() throws {
        let json = """
        {"id":"island-main","kind":"island","x":40,"y":40,"width":720,"height":480,
         "label":"Sketch","style":{},"revision":3,"author":"model",
         "minimized":false,"islandType":"excalidraw"}
        """
        let object = try JSONDecoder().decode(CanvasObject.self, from: Data(json.utf8))
        #expect(object.kind == .island)
        #expect(object.island?.minimized == false)
        #expect(object.island?.islandType == "excalidraw")
        #expect(object.island?.scene == nil)
    }

    @Test("a stored scene round-trips through the journal's JSON")
    func sceneRoundTrips() throws {
        let object = CanvasObject(
            id: "island-main", kind: .island,
            frame: BoardRect(x: 0, y: 0, width: 10, height: 10),
            author: .model,
            island: CanvasObject.IslandPayload(
                minimized: false,
                scene: IslandScene(
                    elementsJSON: #"[{"id":"a","type":"ellipse"}]"#,
                    appState: IslandScene.AppState(scrollX: -4, scrollY: 8, zoom: 1.25)
                )
            )
        )
        let data = try JSONEncoder().encode(object)
        let back = try JSONDecoder().decode(CanvasObject.self, from: data)
        #expect(back == object)
        #expect(back.island?.scene?.zoom == 1.25)
    }
}
