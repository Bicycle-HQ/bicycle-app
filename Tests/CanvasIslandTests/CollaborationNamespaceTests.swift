import Foundation
import Testing
@testable import Whiteboard
@testable import Compose

/// Wave 4 review, item 7: a new diagram's ids are put under the drawing's
/// own prefix, so the model's "A" never collides with an "A" already on the
/// whiteboard. An edit that names an element already there is still one
/// that touches an existing drawing.
@Suite("Collaboration: a new diagram's ids")
struct CollaborationNamespaceTests {

    static let board = CollaborationBoard(nodes: [DiagramNode(id: "A", label: "Old start"),
                                                  DiagramNode(id: "send", label: "Send upload")])

    @Test("ids the answer creates get the prefix everywhere, steps and cue markers included")
    func createdIDsArePrefixed() {
        let ops: [CollaborationOp] = [
            .createNode(id: "A", label: "Start", kind: .action, parent: nil, source: nil),
            .createNode(id: "B", label: "End", kind: .end, parent: nil, source: nil),
            .connect(from: "A", to: "B", condition: nil),
        ]
        let steps = [WalkScript.Draft(narration: "Start at ⟨hl:A⟩ the start.",
                                      ops: [.restyle(id: "A", style: .current)])]
        let (out, outSteps) = CollaborationPlan.namespaced(ops, steps: steps, prefix: "d1a2b_", keeping: [])
        #expect(out == [
            .createNode(id: "d1a2b_A", label: "Start", kind: .action, parent: nil, source: nil),
            .createNode(id: "d1a2b_B", label: "End", kind: .end, parent: nil, source: nil),
            .connect(from: "d1a2b_A", to: "d1a2b_B", condition: nil),
        ])
        #expect(outSteps?.first?.ops == [.restyle(id: "d1a2b_A", style: .current)])
        #expect(outSteps?.first?.narration == "Start at ⟨hl:d1a2b_A⟩ the start.")
        #expect(CollaborationPlan.touchingExisting(out, on: Self.board).ops.isEmpty)
    }

    @Test("an edit of an element the answer did not create is left as written and still rejected")
    func existingIDsStayRejected() {
        let ops: [CollaborationOp] = [
            .createNode(id: "A", label: "Start", kind: .action, parent: nil, source: nil),
            .connect(from: "A", to: "send", condition: nil),
        ]
        let (out, _) = CollaborationPlan.namespaced(ops, steps: nil, prefix: "d1a2b_", keeping: [])
        #expect(out.last == .connect(from: "d1a2b_A", to: "send", condition: nil))
        #expect(CollaborationPlan.touchingExisting(out, on: Self.board).ops == [out.last!])
    }

    @Test("a reserved id the voice already pointed at keeps its name")
    func reservedIDsKeepTheirNames() {
        let ops: [CollaborationOp] = [.createNode(id: "queue", label: "Queue", kind: .container, parent: nil,
                                                  source: nil)]
        let (out, _) = CollaborationPlan.namespaced(ops, steps: nil, prefix: "d1a2b_", keeping: ["queue"])
        #expect(out == ops)
    }
}
