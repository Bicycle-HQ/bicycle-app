import CoreGraphics
import Foundation
import Testing
@testable import Base
@testable import Stage
@testable import Decide

// "Can you go back to the ten thousand feet overview diagram?" showed the diagram on the pause plan, then the
// final plan's walk (answer_shape process) moved the view to the overview text.

private let islandID = "answer-b2c142a3"

private let document = """
root = Card([header, overview, flow, parts, partsEvidence, shot])
header = CardHeader("Canvas, ten thousand feet up", "")
overview = Prose("Canvas is a macOS voice workspace built around a board.", [tBoard])
tBoard = Term("board", "A single project surface: its own islands")
flow = Flow(flowNodes, flowEdges, "One turn, end to end")
flowNodes = [mic]
mic = FlowNode("mic", "Mic", "")
flowEdges = []
parts = Table([pc1])
pc1 = Col("Part", ["Voice loop", "Board"])
partsEvidence = Evidence(["Sources/CanvasMac/AppModel.swift:126"])
shot = Image("The board with two islands", "https://example.com/board.png")
"""

private func v12Board() -> Decide.BoardState {
    let object = CanvasObject(
        id: islandID, kind: .island, frame: BoardRect(x: 0, y: 0, width: 400, height: 300),
        label: "Canvas, ten thousand feet up", author: .model,
        island: .init(minimized: false, islandType: "openui",
                      document: IslandDocument(text: document, status: .complete,
                                               source: .authored(jobID: UUID(), model: "m"))))
    return AppBoardStateProvider.snapshot(objects: [object], islandInView: islandID, subjectIsland: islandID,
                                          openTasks: [], walks: WalkStacks())
}

private let island = Address(surface: islandID)
private let flow = Address(surface: islandID, part: "flow")
private let shot = Address(surface: islandID, part: "shot")

@Suite("VOI-241: show picks carry their reason")
struct VOI241ShowPickTests {

    @Test("part options leave out headers, evidence and terms, and use plain labels; the questions carry them")
    func partOptionsArePlain() throws {
        var board = v12Board()
        // The cue table lists 12 statements; this island fits in them.
        for part in ["header", "partsEvidence", "shot"] {
            #expect(board.places.contains { $0.address == Address(surface: islandID, part: part) }, "\(part) is a place")
        }
        let options = Decide.PlaceWalk.partOptions(under: island, board: board)
        let keys = Set(options.map(\.key))
        for left in ["header", "partsEvidence", "tBoard"] {
            #expect(!keys.contains(Address(surface: islandID, part: left).optionKey), "\(left) is left out")
        }
        #expect(!keys.contains(island.optionKey), "no whole-island option")
        let labels = Dictionary(options.map { ($0.key, $0.label) }, uniquingKeysWith: { a, _ in a })
        #expect(labels[flow.optionKey] == "diagram: One turn, end to end")
        #expect(labels[shot.optionKey] == "image: The board with two islands")
        #expect(labels[Address(surface: islandID, part: "overview").optionKey]?.hasPrefix("text: Canvas is a macOS") == true)
        #expect(labels[Address(surface: islandID, part: "parts").optionKey] == "table: Voice loop, Board")

        board.partsOf = island
        let questions = JevAnswers.questions(for: JevAnswers.QuestionContext(board: board, person: .localPerson))
        #expect(questions["target"] != nil, "the final call keeps its own questions")
        let which = try #require(questions["which_part"] as? [String: Any])
        let criteria = try #require(which["criteria"] as? [String: String])
        #expect(Set(criteria.keys) == keys)
        #expect((questions["names_part"] as? [String: Any])?["type"] as? String == "noul")
    }

    @Test("names_part, which_part and the logged probabilities read from a Jev reply")
    func readsPartAnswersAndProbabilities() throws {
        let read = try VoiceTurnAnswers.turnAnswers([
            "turn_kind": ["choice": "show", "confidence": 0.99],
            "needs_work": ["noul": 0.1],
            "target": ["choice": "I1", "confidence": 0.73, "probabilities": ["I1": 0.73, "none": 0.27]],
            "answer_shape": ["choice": "process", "confidence": 0.71,
                             "probabilities": ["process": 0.71, "prose": 0.24]],
            "names_part": ["noul": 0.88],
            "which_part": ["choice": "I1#flow", "confidence": 0.8, "probabilities": ["I1#flow": 0.8, "I1#p": 0.2]],
        ])
        #expect(read.namesPart == 0.88)
        #expect(read.whichPart == .init("I1#flow", confidence: 0.8))
        let lines = read.probabilityLines("final")
        #expect(lines.count == 3)
        #expect(lines.contains { $0.contains("target") && $0.contains("I1=0.73") })
        #expect(lines.contains { $0.contains("answer_shape") && $0.contains("process=0.71") })
        #expect(lines.contains { $0.contains("which_part") && $0.contains("I1#flow=0.8") })
    }
}
