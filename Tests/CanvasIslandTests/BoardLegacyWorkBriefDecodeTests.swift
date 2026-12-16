import Foundation
import Testing
@testable import Base
@testable import Work

// The standalone work brief was removed on 2026-09-23: the dispatch brief
// composer writes each agent's brief from the conversation and the board
// instead. Boards saved before then still carry `workBrief` and
// `workBriefDeliveries`, and the owner has many of them. They must keep
// loading; the two keys are ignored and drop out on the next save.

@Suite("board files written with a work brief")
struct BoardLegacyWorkBriefDecodeTests {

    /// The shape of a real board file from before the removal: a headless
    /// Codex board with a revision-2 brief and one delivery receipt.
    static let golden = """
    {
      "autoNamed" : true,
      "codexThreadID" : "019a1111-2222-7333-8444-555566667777",
      "createdAt" : 811857956.712062,
      "cwd" : "/Users/example/canvas-mac",
      "id" : "2122B541-10C8-4533-937A-2455B67015D5",
      "lookupSessionID" : "8f0c1f2e-3a4b-4c5d-8e6f-7a8b9c0d1e2f",
      "name" : "Image paste on the board",
      "target" : { "headless" : { "agent" : "codex", "sessionID" : "DF8359ED-EBCE-4DD8-999F-321BAFA68F85" } },
      "workBrief" : {
        "acceptedDecisions" : [],
        "completionCriteria" : ["Dragging two image files onto the board creates two separate image nodes"],
        "constraints" : ["macOS SwiftUI board surface"],
        "goal" : "Verify that dropping two image files onto the board creates two image nodes.",
        "openQuestions" : ["Does the drop handler accept more than one file?"],
        "proposedAssumptions" : ["Both images appear as nodes"],
        "revision" : 2,
        "sources" : [],
        "updatedAt" : 811863683.90535
      },
      "workBriefDeliveries" : [
        {
          "deliveryState" : "handedToRunner",
          "jobID" : "D18A8903-9E15-4D23-9529-3B2514F6B7BF",
          "recordedAt" : 811858235.500208,
          "snapshot" : {
            "content" : {
              "acceptedDecisions" : [],
              "completionCriteria" : ["Pasting an image onto an empty board region adds an image node"],
              "constraints" : ["macOS SwiftUI board surface"],
              "goal" : "Make image paste work on the canvas board.",
              "openQuestions" : [],
              "proposedAssumptions" : [],
              "revision" : 1,
              "sources" : [],
              "updatedAt" : 811858212.191148
            },
            "rendered" : "Goal:\\n- Make image paste work on the canvas board.",
            "revision" : 1,
            "sourceIDs" : []
          }
        }
      ]
    }
    """

    @Test("a board file with workBrief and workBriefDeliveries still decodes")
    func goldenBoardDecodes() throws {
        let board = try JSONDecoder().decode(Board.self, from: Data(Self.golden.utf8))
        #expect(board.id == UUID(uuidString: "2122B541-10C8-4533-937A-2455B67015D5"))
        #expect(board.name == "Image paste on the board")
        #expect(board.cwd == "/Users/example/canvas-mac")
        #expect(board.autoNamed)
        #expect(Set(board.sessions?.map(\.id) ?? [])
                == ["019a1111-2222-7333-8444-555566667777", "8f0c1f2e-3a4b-4c5d-8e6f-7a8b9c0d1e2f"])
        #expect(board.target == .headless(agent: .codex,
                                          sessionID: UUID(uuidString: "DF8359ED-EBCE-4DD8-999F-321BAFA68F85")!))
    }

    @Test("the next save drops both keys and the board still loads")
    func nextSaveDropsTheKeys() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("legacy-work-brief-\(UUID().uuidString)", isDirectory: true)
        let store = BoardStore(directory: directory)
        let board = try JSONDecoder().decode(Board.self, from: Data(Self.golden.utf8))
        try store.save(board)
        let written = try String(contentsOf: directory.appendingPathComponent("\(board.id.uuidString).json"),
                                 encoding: .utf8)
        #expect(!written.contains("workBrief"))
        #expect(try store.loadAll() == [board])
    }
}
