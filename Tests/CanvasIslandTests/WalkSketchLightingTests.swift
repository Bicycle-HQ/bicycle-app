import Foundation
import Testing
@testable import Base
@testable import Stage
@testable import TestSupport

/// Architecture pack: each frame of the island walk lights the matching
/// sketch nodes, mapped by frame index from the stored plan.
@MainActor
@Suite("Walk lights the sketch", .serialized)
struct WalkSketchLightingTests {

    static func pack(_ id: String) throws -> PresentationSkill {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/PresentationSkills/\(id)")
        return try PresentationSkill.load(folder: root, layer: .builtIn)
    }

    static let document = """
    root = Card([walk, inv])
    walk = Part("walk", [flow, loop])
    flow = Flow([], [], "Hops")
    loop = Loop([f1, f2], "One request")
    f1 = Frame("The person speaks", [])
    f2 = Frame("The rules decide", [])
    inv = Part("inventory", [])
    """

    static let plan = #"{"walk":{"action":"a voice turn","frames":[{"lights":"app","caption":"x"},{"lights":"app>rules","caption":"y"}]}}"#

    @Test("a Loop frame lights its sketch node")
    func loopFrameLightsSketchNode() throws {
        let ids = LoopNarrator.sketchLights(skill: try Self.pack("architecture"), planJSON: Self.plan,
                                            document: Self.document, statementID: "loop", frame: 0)
        #expect(ids == ["app"])
    }

    @Test("an edge frame lights both ends and the connector")
    func edgeLightsBothEnds() throws {
        let ids = LoopNarrator.sketchLights(skill: try Self.pack("architecture"), planJSON: Self.plan,
                                            document: Self.document, statementID: "loop", frame: 1)
        #expect(ids == ["app", "rules", "edge:app->rules"])
    }

    @Test("a pack with no lights-sketch visual lights nothing, and a Loop outside the walk section lights nothing")
    func noLightingForPacksWithoutLightsSketch() throws {
        #expect(LoopNarrator.sketchLights(skill: try Self.pack("learn"), planJSON: Self.plan,
                                          document: Self.document, statementID: "loop", frame: 0).isEmpty)
        #expect(LoopNarrator.sketchLights(skill: try Self.pack("architecture"), planJSON: Self.plan,
                                          document: Self.document, statementID: "other", frame: 0).isEmpty)
    }

    @Test("lighting the sketch does not move the board's camera")
    func islandKeepsCameraWhenSketchHidden() {
        let boardID = UUID()
        let board = BoardCanvasCoordinator(boardID: boardID, sessionID: "s", events: [],
                                           appendEvent: { _ in }, narrationSink: { _ in }, sendToPage: { _, _ in })
        let before = board.canvas.glideTarget
        board.lightSketch(["app", "rules"])
        #expect(board.canvas.glideTarget == before)
    }
}
