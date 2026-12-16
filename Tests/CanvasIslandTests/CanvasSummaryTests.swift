import Foundation
import Testing
@testable import Base

@Suite("CanvasSummary")
struct CanvasSummaryTests {
    static func doc(_ objects: [CanvasObject]) -> CanvasDocument {
        var d = CanvasDocument()
        for o in objects { _ = d.apply(CanvasWrite(op: .create(o), baseRevision: nil, author: o.author)) }
        return d
    }

    @Test("nodes and edges render by id; islands and decoration are left out")
    func rendersIdsAndEdges() {
        let a = CanvasObject(id: "auth", kind: .node, frame: .zero, label: "AuthService", author: .model)
        let b = CanvasObject(id: "store", kind: .node, frame: .zero, label: "Session Store", author: .user)
        let e = CanvasObject(id: "edge:auth->store", kind: .edge, frame: .zero, author: .model,
                             edge: .init(from: "auth", to: "store", edgeLabel: "writes"))
        let island = CanvasObject(id: "island-1", kind: .island, frame: .zero, author: .user,
                                  island: .init(minimized: false))
        let s = CanvasSummary(document: Self.doc([a, b, e, island]))
        #expect(s.nodes.map(\.id) == ["auth", "store"])
        #expect(s.edges == [.init(from: "auth", to: "store", label: "writes")])
        let text = s.render()
        #expect(text.contains("auth \"AuthService\""))
        #expect(text.contains("auth -> store \"writes\""))
        #expect(!text.contains("island"))
    }

    @Test("an empty document is empty and renders nothing")
    func emptyRendersNothing() {
        let s = CanvasSummary(document: CanvasDocument())
        #expect(s.isEmpty)
        #expect(s.render().isEmpty)
    }

    @Test("beyond the cap only the first N are listed and the rest counted")
    func capped() {
        let nodes = (0..<50).map { CanvasObject(id: "n\($0)", kind: .node, frame: .zero, label: "N\($0)", author: .model) }
        let text = CanvasSummary(document: Self.doc(nodes)).render(cap: 40)
        #expect(text.contains("and 10 more"))
        #expect(!text.contains("n49 "))
    }

    @Test("an edge between two islands is not part of the diagram summary")
    func conversationEdgesExcluded() {
        let auth = CanvasObject(id: "auth", kind: .node, frame: .zero, label: "AuthService", author: .model)
        let store = CanvasObject(id: "store", kind: .node, frame: .zero, label: "Session Store", author: .user)
        let diagramEdge = CanvasObject(id: "edge:auth->store", kind: .edge, frame: .zero, author: .model,
                                       edge: .init(from: "auth", to: "store", edgeLabel: "writes"))
        let working = CanvasObject(id: "working-1", kind: .island, frame: .zero, author: .model,
                                   island: .init(minimized: false))
        let answer = CanvasObject(id: "answer-1", kind: .island, frame: .zero, author: .model,
                                  island: .init(minimized: false))
        let conversationEdge = CanvasObject(id: "edge:working-1->answer-1", kind: .edge, frame: .zero, author: .model,
                                            edge: .init(from: "working-1", to: "answer-1", edgeLabel: nil))
        let document = Self.doc([auth, store, diagramEdge, working, answer, conversationEdge])

        let summary = CanvasSummary(document: document)
        #expect(summary.edges.map(\.from) == ["auth"])
        #expect(!summary.render().contains("working-1"))
        #expect(CanvasSummary.isConversationEdge(conversationEdge, in: document))
        #expect(!CanvasSummary.isConversationEdge(diagramEdge, in: document))
    }

    // MARK: - Nesting (VOI-44: the model is told which node a node sits in)

    @Test("a nested node is indented two spaces under its parent's line")
    func nestedNodesAreIndented() {
        let gateway = CanvasObject(id: "gateway", kind: .node, frame: .zero, label: "Gateway", author: .model)
        let router = CanvasObject(id: "router", kind: .node, frame: .zero, label: "Router", author: .model,
                                  parentID: "gateway")
        let table = CanvasObject(id: "table", kind: .node, frame: .zero, label: "Table", author: .model,
                                 parentID: "router")
        let text = CanvasSummary(document: Self.doc([gateway, router, table])).render()
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        #expect(lines.contains("gateway \"Gateway\""))
        #expect(lines.contains("  router \"Router\""))
        #expect(lines.contains("    table \"Table\""))
        // A child is listed directly under its own parent, not at the end of
        // a flat alphabetical list — "table" sorts last but is drawn second.
        #expect(lines.firstIndex(of: "  router \"Router\"")
            == lines.firstIndex(of: "gateway \"Gateway\"").map { $0 + 1 })
        #expect(lines.firstIndex(of: "    table \"Table\"")
            == lines.firstIndex(of: "  router \"Router\"").map { $0 + 1 })
    }

    @Test("the cap counts nested nodes, not just top-level ones")
    func capCountsNestedNodes() {
        // 25 top-level nodes, one child each: 50 nodes, so a cap of 40
        // leaves 10 unlisted even though only 25 sit at the top level.
        var objects: [CanvasObject] = []
        for index in 0..<25 {
            objects.append(CanvasObject(id: "p\(index)", kind: .node, frame: .zero,
                                        label: "P\(index)", author: .model))
            objects.append(CanvasObject(id: "p\(index)-c", kind: .node, frame: .zero,
                                        label: "C\(index)", author: .model, parentID: "p\(index)"))
        }
        let summary = CanvasSummary(document: Self.doc(objects))
        #expect(summary.nodes.count == 50)
        #expect(summary.render(cap: 40).contains("and 10 more"))
    }

    /// VOI-44. A collapsed subtree is off the canvas as far as the person can
    /// see, so listing its nodes would describe a picture nobody is looking
    /// at. One line in their place says what is there and how much of it, and
    /// names the node the model has to expand to get it back.
    @Test("a collapsed subtree is one counted line in place of the hidden nodes")
    func hiddenNodesRenderAsOneLine() {
        let auth = CanvasObject(id: "auth", kind: .node, frame: .zero, label: "AuthService", author: .model)
        let signIn = CanvasObject(id: "auth/signIn", kind: .node, frame: .zero, label: "signIn",
                                  author: .model, parentID: "auth", hidden: true)
        let signOut = CanvasObject(id: "auth/signOut", kind: .node, frame: .zero, label: "signOut",
                                   author: .model, parentID: "auth", hidden: true)
        let summary = CanvasSummary(document: Self.doc([auth, signIn, signOut]))

        #expect(summary.nodes.map(\.id) == ["auth"], "a hidden node is not listed")
        let lines = summary.render().split(separator: "\n").map(String.init)
        #expect(lines.contains("auth \"AuthService\""))
        #expect(lines.contains("  (2 parts hidden inside AuthService)"))
        #expect(!lines.contains { $0.contains("signIn") })
    }

    @Test("an edge into a hidden node is left out, and one hidden part is singular")
    func hiddenEdgesAndSingular() {
        let auth = CanvasObject(id: "auth", kind: .node, frame: .zero, label: "AuthService", author: .model)
        let signIn = CanvasObject(id: "auth/signIn", kind: .node, frame: .zero, label: "signIn",
                                  author: .model, parentID: "auth", hidden: true)
        let edge = CanvasObject(id: "edge:auth->auth/signIn", kind: .edge, frame: .zero, author: .model,
                                edge: .init(from: "auth", to: "auth/signIn", edgeLabel: nil))
        let summary = CanvasSummary(document: Self.doc([auth, signIn, edge]))

        #expect(summary.edges.isEmpty, "an edge the person cannot see is not a fact about the diagram")
        #expect(summary.render().contains("  (1 part hidden inside AuthService)"))
    }

    @Test("a note is anchored beside its node, never inside it, so it is not indented")
    func notesAreNotIndented() {
        // `LayeredLayout` hangs a note off the side of the node it annotates,
        // and `ElementMapping.render` leaves that node's own label centred
        // rather than moving it into a container band — the summary has to
        // describe the same picture.
        let auth = CanvasObject(id: "auth", kind: .node, frame: .zero, label: "AuthService", author: .model)
        let note = CanvasObject(id: "note:auth:1", kind: .note, frame: .zero, label: "entry point",
                                author: .model, parentID: "auth")
        let summary = CanvasSummary(document: Self.doc([auth, note]))
        #expect(summary.nodes.allSatisfy { $0.depth == 0 })
        #expect(summary.nodes.allSatisfy { $0.parentID == nil })
        let lines = summary.render().split(separator: "\n").map(String.init)
        #expect(lines.contains("auth \"AuthService\""))
        #expect(lines.contains("note:auth:1 \"entry point\""))
        #expect(!lines.contains { $0.hasPrefix(" ") }, "nothing is nested, so nothing is indented")
    }
}
