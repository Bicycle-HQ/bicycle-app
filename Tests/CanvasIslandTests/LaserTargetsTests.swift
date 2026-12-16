import Foundation
import Testing
@testable import Base
@testable import Stage

/// The laser names what it pointed at when it is sure, and fails open (the
/// screenshot goes as today) when it is not. Pure geometry first, then the
/// island mapping, then the board rules that make a hit not confident.
struct LaserTargetsTests {
    static let a = LaserCandidate(id: "A", label: "A", frame: BoardRect(x: 0, y: 0, width: 100, height: 50))
    static let b = LaserCandidate(id: "B", label: "B", frame: BoardRect(x: 200, y: 0, width: 100, height: 50))
    static let c = LaserCandidate(id: "C", label: "C", frame: BoardRect(x: 400, y: 0, width: 100, height: 50))
    static let board = [a, b, c]

    /// A closed loop round `rect`, `pad` outside it.
    static func loop(around rect: BoardRect, pad: Double = 20) -> LaserStroke {
        let cx = rect.midX, cy = rect.midY
        let rx = rect.width / 2 + pad, ry = rect.height / 2 + pad
        let points = (0...24).map { step -> BoardPoint in
            let angle = Double(step) / 24 * 2 * Double.pi
            return BoardPoint(x: cx + rx * cos(angle), y: cy + ry * sin(angle))
        }
        return LaserStroke(points: points)
    }

    static func dot(_ x: Double, _ y: Double) -> LaserStroke {
        LaserStroke(points: [BoardPoint(x: x, y: y)])
    }

    // MARK: - Geometry

    @Test("a closed loop around B names B, circled")
    func loopAroundB() {
        let result = LaserTargets.resolve(strokes: [Self.loop(around: Self.b.frame)], candidates: Self.board)
        #expect(result.targets.map(\.id) == ["B"])
        #expect(result.targets.first?.how == .circled)
        #expect(result.confident)
        #expect(result.reason == "ok")
    }

    @Test("a dot on A names A, touched")
    func dotOnA() {
        let result = LaserTargets.resolve(strokes: [Self.dot(50, 25)], candidates: Self.board)
        #expect(result.targets.map(\.id) == ["A"])
        #expect(result.targets.first?.how == .touched)
        #expect(result.confident)
    }

    @Test("a line under C names C, underlined")
    func underlineC() {
        let stroke = LaserStroke(points: (0...5).map { BoardPoint(x: 400 + Double($0) * 20, y: 60 + Double($0 % 2)) })
        let result = LaserTargets.resolve(strokes: [stroke], candidates: Self.board)
        #expect(result.targets.map(\.id) == ["C"])
        #expect(result.targets.first?.how == .underlined)
        #expect(result.confident)
    }

    @Test("a loop around A and B names both, the one filling more of the loop first")
    func loopAroundTwo() {
        let small = LaserCandidate(id: "A", label: "A", frame: BoardRect(x: 0, y: 0, width: 100, height: 50))
        let big = LaserCandidate(id: "B", label: "B", frame: BoardRect(x: 200, y: 0, width: 100, height: 80))
        let corners = [BoardPoint(x: -20, y: -20), BoardPoint(x: 320, y: -20), BoardPoint(x: 320, y: 100),
                       BoardPoint(x: -20, y: 100), BoardPoint(x: -20, y: -18)]
        let result = LaserTargets.resolve(strokes: [LaserStroke(points: corners)], candidates: [small, big, Self.c])
        #expect(result.targets.map(\.id) == ["B", "A"])
        #expect(result.targets.allSatisfy { $0.how == .circled })
        #expect(result.confident)
    }

    @Test("a dot on a box inside a group names the box, not the group")
    func nestedBox() {
        let group = LaserCandidate(id: "A", label: "A", frame: BoardRect(x: 0, y: 0, width: 300, height: 200))
        let inner = LaserCandidate(id: "B", label: "B", frame: BoardRect(x: 50, y: 50, width: 60, height: 40))
        let result = LaserTargets.resolve(strokes: [Self.dot(70, 70)], candidates: [group, inner])
        #expect(result.targets.map(\.id) == ["B"])
        #expect(result.confident)
    }

    @Test("a stroke on empty space is not confident: no_targets")
    func emptySpace() {
        let result = LaserTargets.resolve(strokes: [Self.dot(1000, 1000)], candidates: Self.board)
        #expect(result.targets.isEmpty)
        #expect(!result.confident)
        #expect(result.reason == "no_targets")
    }

    @Test("a zig-zag over five boxes is ambiguous")
    func zigZag() {
        let boxes = (0..<5).map { index in
            LaserCandidate(id: ["A", "B", "C", "D", "E"][index], label: ["A", "B", "C", "D", "E"][index],
                           frame: BoardRect(x: Double(index) * 120, y: 0, width: 100, height: 50))
        }
        let points = (0..<30).map { BoardPoint(x: 10 + Double($0) * 19, y: $0 % 2 == 0 ? 10 : 40) }
        let result = LaserTargets.resolve(strokes: [LaserStroke(points: points)], candidates: boxes)
        #expect(!result.confident)
        #expect(result.reason == "ambiguous")
        #expect(result.targets.count <= 3)
    }

    @Test("more than three hits are capped at three")
    func capped() {
        let boxes = (0..<4).map { index in
            LaserCandidate(id: ["A", "B", "C", "D"][index], label: ["A", "B", "C", "D"][index],
                           frame: BoardRect(x: Double(index) * 60, y: 0, width: 40, height: 40))
        }
        let corners = [BoardPoint(x: -20, y: -20), BoardPoint(x: 240, y: -20), BoardPoint(x: 240, y: 60),
                       BoardPoint(x: -20, y: 60), BoardPoint(x: -20, y: -18)]
        let result = LaserTargets.resolve(strokes: [LaserStroke(points: corners)], candidates: boxes)
        #expect(result.targets.count == 3)
        #expect(!result.confident)
    }

    @Test("a stroke mostly on empty space with one box on its way is ambiguous")
    func lowCoverage() {
        // Two of 30 points on A: under the lone-touch floor of 0.1.
        let points = (0..<30).map { BoardPoint(x: 90 + Double($0) * 10, y: 25) }
        let result = LaserTargets.resolve(strokes: [LaserStroke(points: points)], candidates: [Self.a])
        #expect(!result.confident)
        #expect(result.reason == "ambiguous")
    }

    /// Ten points x=100...190 at y=25: one (x=100) on A, coverage 0.1.
    static let labelStroke = LaserStroke(points: (0..<10).map { BoardPoint(x: 100 + Double($0) * 10, y: 25) })

    @Test("a low-coverage lone touch with rivals 12 or more away is confident")
    func loneTouchClear() {
        let rival = LaserCandidate(id: "R", label: "R", frame: BoardRect(x: 202, y: 0, width: 100, height: 50))
        let island = LaserCandidate(id: "I", label: "I", frame: BoardRect(x: 0, y: 0, width: 400, height: 400),
                                    circleOnly: true)
        let result = LaserTargets.resolve(strokes: [Self.labelStroke], candidates: [Self.a, rival, island])
        #expect(result.confident)
        #expect(result.targets.map(\.id) == ["A"])
    }

    @Test("a low-coverage lone touch with a rival within 12 is ambiguous")
    func loneTouchCrowded() {
        let rival = LaserCandidate(id: "R", label: "R", frame: BoardRect(x: 196, y: 0, width: 100, height: 50))
        let result = LaserTargets.resolve(strokes: [Self.labelStroke], candidates: [Self.a, rival])
        #expect(!result.confident)
        #expect(result.reason == "ambiguous")
    }

    @Test("a stroke over a blocked region keeps its hints but is not confident")
    func blocked() {
        let blocker = LaserBlocker(frame: BoardRect(x: 0, y: 0, width: 100, height: 50), reason: "web_island")
        let result = LaserTargets.resolve(strokes: [Self.dot(50, 25)], candidates: Self.board, blockers: [blocker])
        #expect(result.targets.map(\.id) == ["A"])
        #expect(!result.confident)
        #expect(result.reason == "web_island")
    }

    // MARK: - Island mapping

    static let scene = BoardRect(x: 10, y: 20, width: 30, height: 40)
    static let islandFrame = BoardRect(x: 100, y: 200, width: 600, height: 400)

    static func mapped(boardZoom: Double, islandZoom: Double, scrollX: Double = 0, scrollY: Double = 0,
                       titleBar: Double = 40) -> BoardRect? {
        LaserTargets.islandBoardRect(scene: scene, islandFrame: islandFrame, titleBarPoints: titleBar,
                                     islandZoom: islandZoom, scrollX: scrollX, scrollY: scrollY,
                                     boardZoom: boardZoom)
    }

    @Test("island mapping at board zoom 1, island zoom 1")
    func mapping11() {
        #expect(Self.mapped(boardZoom: 1, islandZoom: 1) == BoardRect(x: 110, y: 260, width: 30, height: 40))
    }

    @Test("island mapping at board zoom 0.5: the title bar and the scene grow in board units")
    func mappingHalf() {
        #expect(Self.mapped(boardZoom: 0.5, islandZoom: 1) == BoardRect(x: 120, y: 320, width: 60, height: 80))
    }

    @Test("island mapping at board zoom 2, island zoom 2")
    func mapping22() {
        #expect(Self.mapped(boardZoom: 2, islandZoom: 2) == BoardRect(x: 110, y: 240, width: 30, height: 40))
    }

    @Test("island mapping scrolled, island zoom 2")
    func mappingScrolled() {
        #expect(Self.mapped(boardZoom: 1, islandZoom: 2, scrollX: 5, scrollY: -10)
            == BoardRect(x: 130, y: 260, width: 60, height: 80))
    }

    @Test("island mapping lifted: no title bar")
    func mappingLifted() {
        #expect(Self.mapped(boardZoom: 1, islandZoom: 1, titleBar: 0) == BoardRect(x: 110, y: 220, width: 30, height: 40))
    }

    @Test("island mapping with an unusable zoom is nil")
    func mappingUnusable() {
        #expect(Self.mapped(boardZoom: 0, islandZoom: 1) == nil)
        #expect(Self.mapped(boardZoom: 1, islandZoom: .nan) == nil)
    }

    // MARK: - The board: candidates and fail-open

    static let sketchID = "sketch"

    static func island(_ id: String, type: String, frame: BoardRect, label: String? = nil,
                       minimized: Bool = false) -> CanvasObject {
        CanvasObject(id: id, kind: .island, frame: frame, label: label ?? id, author: .model,
                     island: CanvasObject.IslandPayload(minimized: minimized, islandType: type))
    }

    static func node(_ id: String, _ frame: BoardRect, hidden: Bool = false) -> CanvasObject {
        CanvasObject(id: id, kind: .node, frame: frame, label: id, author: .user, hidden: hidden)
    }

    /// A sketch island at (0,0) 1000×800, live, title bar 40 pt, camera at
    /// rest: scene (x, y) sits at board (x, y + 40) at board zoom 1.
    static func sketchBoard(objects: [CanvasObject], others: [CanvasObject] = [],
                            camera: IslandScene.AppState? = IslandScene.AppState(),
                            live: Bool = true, presented: Bool = false) -> LaserBoard {
        LaserBoard(
            islands: [island(sketchID, type: "excalidraw", frame: BoardRect(x: 0, y: 0, width: 1000, height: 800),
                             label: "Sketch")] + others,
            sketchObjects: objects, sketchIslandID: sketchID, sketchCamera: camera,
            titleBarPoints: [sketchID: 40], boardZoom: 1, presented: presented,
            liveIslands: live ? [sketchID] : [])
    }

    @Test("a dot on a sketch box names it, in the sketch island, mapped to board space")
    func sketchBox() {
        let board = Self.sketchBoard(objects: [Self.node("A", BoardRect(x: 100, y: 100, width: 100, height: 50))])
        let result = LaserCandidates.resolve(strokes: [Self.dot(150, 165)], board: board)
        #expect(result.targets.map(\.id) == ["A"])
        #expect(result.targets.first?.islandID == Self.sketchID)
        #expect(result.targets.first?.islandName == "Sketch")
        #expect(result.confident)
        // Scene space (150, 125) is not where the box is on the board.
        #expect(!LaserCandidates.resolve(strokes: [Self.dot(150, 115)], board: board).confident)
    }

    @Test("a hidden object is skipped")
    func hiddenSkipped() {
        let board = Self.sketchBoard(objects: [Self.node("A", BoardRect(x: 100, y: 100, width: 100, height: 50),
                                                         hidden: true)])
        let result = LaserCandidates.resolve(strokes: [Self.dot(150, 165)], board: board)
        #expect(result.targets.isEmpty)
        #expect(!result.confident)
    }

    @Test("a stroke on a web, preview or image island is not confident")
    func webIsland() {
        for type in ["webview", "preview", "image"] {
            let web = Self.island("B", type: type, frame: BoardRect(x: 2000, y: 0, width: 400, height: 300))
            let board = Self.sketchBoard(objects: [], others: [web])
            let result = LaserCandidates.resolve(strokes: [Self.dot(2100, 100)], board: board)
            #expect(!result.confident, "\(type)")
            #expect(result.reason == "web_island", "\(type)")
        }
    }

    @Test("a stroke where islands overlap is not confident")
    func overlap() {
        let other = Self.island("B", type: "openui", frame: BoardRect(x: 900, y: 0, width: 400, height: 300))
        let board = Self.sketchBoard(objects: [Self.node("A", BoardRect(x: 900, y: 0, width: 80, height: 50))],
                                     others: [other])
        let result = LaserCandidates.resolve(strokes: [Self.dot(940, 60)], board: board)
        #expect(!result.confident)
        #expect(result.reason == "overlap")
    }

    @Test("a sketch that is not live, has no camera, or is presented is not confident")
    func sketchNotReadable() {
        let box = [Self.node("A", BoardRect(x: 100, y: 100, width: 100, height: 50))]
        #expect(!LaserCandidates.resolve(strokes: [Self.dot(150, 165)], board: Self.sketchBoard(objects: box, live: false)).confident)
        #expect(!LaserCandidates.resolve(strokes: [Self.dot(150, 165)], board: Self.sketchBoard(objects: box, camera: nil)).confident)
        #expect(!LaserCandidates.resolve(strokes: [Self.dot(150, 165)], board: Self.sketchBoard(objects: box, presented: true)).confident)
    }

    @Test("circling a whole island names the island")
    func circleIsland() {
        let other = Self.island("B", type: "openui", frame: BoardRect(x: 2000, y: 0, width: 400, height: 300))
        let board = Self.sketchBoard(objects: [], others: [other])
        let result = LaserCandidates.resolve(strokes: [Self.loop(around: other.frame, pad: 40)], board: board)
        #expect(result.targets.map(\.id) == ["B"])
        #expect(result.confident)
    }

    // MARK: - What the turn reads

    static let confident = LaserResolution(
        targets: [LaserTarget(id: "A", label: "A", how: .circled, islandID: "sketch", islandName: "Sketch")],
        confident: true, reason: "ok")
    static let unsure = LaserResolution(
        targets: [LaserTarget(id: "A", label: "A", how: .touched)], confident: false, reason: "ambiguous")

    @Test("a capture still running makes a confident resolution send the image")
    func pendingFailsOpen() {
        let marks = LaserMarks(strokeCount: 1, imagePNG: Data("png".utf8), capturePending: true,
                               resolution: Self.confident)
        #expect(marks.sendsImage)
        #expect(marks.turnMode == "image")
        #expect(marks.fallbackReason == "pending")
    }

    @Test("a confident resolution sends text, not the image")
    func confidentSendsText() {
        let marks = LaserMarks(strokeCount: 1, imagePNG: Data("png".utf8), resolution: Self.confident)
        #expect(!marks.sendsImage)
        #expect(marks.turnMode == "text")
        #expect(marks.promptLines == ["Pointed at with the laser: A (A) [circled], in island Sketch"])
    }

    // MARK: - Spill vs reach, empty strokes

    /// A sketch island S holding item A, with a web island W to its right at `webX`.
    static let itemA = LaserCandidate(id: "A", label: "A", frame: BoardRect(x: 50, y: 50, width: 100, height: 50),
                                      islandID: "S", islandName: "Sketch")
    static func sketchBoard(webX: Double, webFrame: BoardRect? = nil)
        -> (candidates: [LaserCandidate], blockers: [LaserBlocker]) {
        let web = webFrame ?? BoardRect(x: webX, y: 0, width: 200, height: 200)
        let sketch = LaserCandidate(id: "S", label: "Sketch", frame: BoardRect(x: 0, y: 0, width: web.minX - 1, height: 200),
                                    circleOnly: true)
        return ([sketch, itemA], [LaserBlocker(frame: web, reason: "web_island", islandID: "W")])
    }

    @Test("a loop round a sketch item that spills a few points onto a web island stays confident")
    func spillIgnored() {
        let (candidates, blockers) = Self.sketchBoard(webX: 168)
        let result = LaserTargets.resolve(strokes: [Self.loop(around: Self.itemA.frame)],
                                          candidates: candidates, blockers: blockers)
        #expect(result.targets.map(\.id) == ["A"])
        #expect(result.confident)
        #expect(result.blockerIslandID == nil)
        #expect((result.spill["W"] ?? 0) > 0)
        #expect((result.spill["W"] ?? 1) <= LaserTargets.spillShare)
    }

    @Test("the same loop with 40% of its points on the web island reaches it: not confident")
    func reachByShare() {
        let (candidates, blockers) = Self.sketchBoard(webX: 130)
        let result = LaserTargets.resolve(strokes: [Self.loop(around: Self.itemA.frame)],
                                          candidates: candidates, blockers: blockers)
        #expect(!result.confident)
        #expect(result.reason == "web_island")
        #expect(result.blockerIslandID == "W")
    }

    @Test("a loop that encloses a corner of the web island reaches it, even with a small share")
    func reachByCorner() {
        let (candidates, blockers) = Self.sketchBoard(webX: 0, webFrame: BoardRect(x: 150, y: 60, width: 200, height: 10))
        let result = LaserTargets.resolve(strokes: [Self.loop(around: Self.itemA.frame)],
                                          candidates: candidates, blockers: blockers)
        #expect(!result.confident)
        #expect(result.reason == "web_island")
        #expect(result.blockerIslandID == "W")
    }

    @Test("a stroke mostly on a web island is not confident")
    func mostlyOnWeb() {
        let (candidates, blockers) = Self.sketchBoard(webX: 168)
        let stroke = LaserStroke(points: [160, 170, 180, 190].map { BoardPoint(x: $0, y: 50) })
        let result = LaserTargets.resolve(strokes: [stroke], candidates: candidates, blockers: blockers)
        #expect(!result.confident)
        #expect(result.reason == "web_island")
        #expect(result.blockerIslandID == "W")
    }

    @Test("a circle on A and a dot on empty board names A; the dot is ignored")
    func emptyStrokeIgnored() {
        let result = LaserTargets.resolve(strokes: [Self.loop(around: Self.a.frame), Self.dot(1000, 1000)],
                                          candidates: [Self.a])
        #expect(result.targets.map(\.id) == ["A"])
        #expect(result.confident)
        #expect(result.ignored == 1)
    }

    @Test("only empty strokes is no_targets")
    func onlyEmpty() {
        let result = LaserTargets.resolve(strokes: [Self.dot(1000, 1000), Self.dot(2000, 10)], candidates: [Self.a])
        #expect(!result.confident)
        #expect(result.reason == "no_targets")
    }

    @Test("an overlap or presented blocker still blocks on any one point")
    func strictBlockers() {
        let loop = Self.loop(around: Self.a.frame)
        let corner = loop.points[0]
        let overlap = LaserBlocker(frame: BoardRect(x: corner.x - 1, y: corner.y - 1, width: 2, height: 2), reason: "overlap")
        let one = LaserTargets.resolve(strokes: [loop], candidates: [Self.a], blockers: [overlap])
        #expect(!one.confident)
        #expect(one.reason == "overlap")
        let presented = LaserTargets.resolve(strokes: [loop], candidates: [Self.a],
                                             blockers: [LaserBlocker(frame: .infinite, reason: "presented")])
        #expect(!presented.confident)
        #expect(presented.reason == "presented")
    }
}
