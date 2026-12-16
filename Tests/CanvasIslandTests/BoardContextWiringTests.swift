import CoreGraphics
import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase
@testable import Whiteboard
@testable import Decide
@testable import Compose
@testable import Stage

/// Round 1, T4/T5: the central record wired to the live sources. A user
/// edit on the canvas becomes a `ChangeLog` event, and the voice prompt,
/// Jev's state, the island author and the brief composer all read it from
/// the one record `BoardContextProvider` builds per turn. No model runs.
@Suite("Board context wiring")
@MainActor
struct BoardContextWiringTests {

    private final class NeverFiresClock: DeltaCoalescerClock, @unchecked Sendable {
        func now() async -> TimeInterval { 0 }
        func scheduleFlush(deadline: TimeInterval, action: @escaping @Sendable () async -> Void) async {}
    }

    @MainActor
    private struct Board {
        let id = UUID()
        let registry = CanvasCoordinatorRegistry()
        let coordinator: BoardCanvasCoordinator
        let provider: BoardContextProvider

        init(objects: [CanvasObject]) throws {
            let id = self.id
            let events = try objects.map { object -> JournalEvent in
                let json = String(data: try JSONEncoder().encode(object), encoding: .utf8)!
                return JournalEvent(sessionID: "sess-1", boardID: id, kind: .canvasObjectCreated(CanvasEventPayload(
                    objectID: object.id, objectJSON: json, revision: object.revision,
                    author: object.author.rawValue)))
            }
            coordinator = BoardCanvasCoordinator(
                boardID: id, sessionID: "sess-1", events: events, appendEvent: { _ in },
                narrationSink: { _ in }, sendToPage: { _, _ in }, clock: NeverFiresClock())
            registry.register(coordinator, for: id)
            provider = BoardContextProvider(registry: registry)
            let registry = self.registry
            provider.flushNarration = { boardID in
                _ = await registry.coordinator(for: boardID)?.flushNarration(reason: .turnBoundary)
            }
        }

        func turn(_ utterance: String, after earlier: [ConversationMessage] = []) async {
            await provider.turnStarted(boardID: id, messages: earlier + [ConversationMessage(role: .user, text: utterance)],
                                       utterance: utterance)
        }
    }

    @Test("live project layout is shared by voice and Jev and refreshes after generated files")
    func projectLayoutRefreshes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("web/saral-landing"), withIntermediateDirectories: true)
        let board = try Board(objects: [])
        board.provider.setProjectRoot(root.path, for: board.id)
        await board.turn("Show the landing page")
        #expect(board.provider.record(for: board.id).facts.projectLayout?.text.contains("web/saral-landing/") == true)
        let mockup = root.appendingPathComponent("design/mockups/first-launch")
        try FileManager.default.createDirectory(at: mockup, withIntermediateDirectories: true)
        try Data("private contents".utf8).write(to: mockup.appendingPathComponent("index.html"))
        await board.turn("Render the onboarding mockup")
        let record = board.provider.record(for: board.id)
        let layout = try #require(record.facts.projectLayout)
        #expect(layout.text.contains("design/mockups/first-launch/index.html"))
        #expect(!layout.text.contains("private contents"))
        #expect(BoardContextViews.voicePromptSection(record).contains(layout.text))
        let jev = try #require(BoardContextViews.jevState(record)["projectLayout"] as? [String: String])
        #expect(jev["listing"] == layout.text)
        #expect(jev["root"] == root.path)
    }

    @Test("project listing excludes hidden, generated and symlink paths and stays bounded")
    func projectLayoutBounds() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for path in [".git", "node_modules", "Models", "design/mockups/first-launch", "web/saral-landing"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("linked"), withDestinationURL: root.appendingPathComponent("web"))
        for n in 0..<200 { try Data().write(to: root.appendingPathComponent("file-\(n).txt")) }
        let listing = try #require(ProjectDirectoryLayout.read(root: root.path, maximumEntries: 15))
        #expect(listing.text.split(separator: "\n").filter { $0.hasPrefix("- ") }.count <= 15)
        #expect(!listing.text.contains("node_modules"))
        #expect(!listing.text.contains(".git"))
        #expect(!listing.text.contains("Models/"))
        #expect(!listing.text.contains("linked"))
        #expect(listing.text.contains("design/mockups/first-launch/"))
        #expect(listing.text.contains("web/saral-landing/"))
        #expect(listing.text.contains("Additional entries omitted"))
    }

    @Test("a large sibling web project does not hide the landing page project")
    func projectLayoutSharesNestedBudget() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let large = root.appendingPathComponent("web/excalidraw-island")
        let landing = root.appendingPathComponent("web/saral-landing")
        try FileManager.default.createDirectory(at: large, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: landing, withIntermediateDirectories: true)
        for index in 0..<200 { try Data().write(to: large.appendingPathComponent("asset-\(index).js")) }
        try Data().write(to: landing.appendingPathComponent("package.json"))
        let layout = try #require(ProjectDirectoryLayout.read(root: root.path, maximumEntries: 20))
        #expect(layout.text.contains("web/excalidraw-island/"))
        #expect(layout.text.contains("web/saral-landing/package.json"))
        #expect(layout.text.split(separator: "\n").filter { $0.hasPrefix("- ") }.count <= 20)
    }

    @Test("long filesystem names keep directory context within its character budget")
    func projectLayoutCharacterBudget() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("design/mockups/first-launch"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("web/saral-landing"), withIntermediateDirectories: true)
        var names: [String] = []
        for index in 0..<60 {
            let name = "conversation-\(index)-" + String(repeating: "x", count: 180) + ".txt"
            names.append(name)
            try Data().write(to: root.appendingPathComponent(name))
        }
        let listing = try #require(ProjectDirectoryLayout.read(root: root.path, maximumCharacters: 1000))
        #expect(listing.text.count <= 1000)
        #expect(listing.text.contains("design/mockups/first-launch/"))
        #expect(listing.text.contains("web/saral-landing/"))
        #expect(listing.text.contains("Additional entries omitted."))
        for line in listing.text.split(separator: "\n") where line.hasPrefix("- conversation-") {
            #expect(names.contains(String(line.dropFirst(2))))
        }
    }

    @Test("selected preview evidence stops anchoring after focus moves to the whiteboard")
    func previewSelectionFollowsFocus() throws {
        let board = try Board(objects: [])
        let preview = try board.coordinator.revealPreview(url: "http://127.0.0.1:5173/", title: "Landing", projectPath: "/repo")
        let selection = try #require(PreviewSelection.capture(["url": "http://127.0.0.1:5173/", "tag": "h1", "text": "Welcome", "locator": "h1"], islandID: preview.id, projectPath: "/repo", sourceDirectory: "web/saral-landing", expectedURL: URL(string: "http://127.0.0.1:5173/")!))
        board.provider.setPreviewSelection(selection, for: board.id)
        #expect(board.provider.record(for: board.id).facts.previewSelection == selection)
        board.coordinator.contextMirror.islandInViewChanged(nil)
        #expect(board.provider.record(for: board.id).facts.previewSelection == nil)
        board.coordinator.contextMirror.islandInViewChanged(preview.id)
        #expect(board.provider.record(for: board.id).facts.previewSelection == nil)
    }

    private static func node(_ id: String, _ label: String, x: Double) -> CanvasObject {
        CanvasObject(id: id, kind: .node, frame: BoardRect(x: x, y: 100, width: 120, height: 60),
                     label: label, revision: 1, author: .model)
    }

    /// Start → Fail → Retry, drawn by a model.
    private static func flow() -> [CanvasObject] {
        [node("start", "Start", x: 0), node("fail", "Fail", x: 200), node("retry", "Retry", x: 400),
         CanvasObject(id: "edge:start->fail", kind: .edge, frame: .zero, revision: 1, author: .model,
                      edge: .init(from: "start", to: "fail")),
         CanvasObject(id: "edge:fail->retry", kind: .edge, frame: .zero, revision: 1, author: .model,
                      edge: .init(from: "fail", to: "retry"))]
    }

    /// The page sending back the Retry node, its box dragged to `x`.
    private static func dragRetry(on board: Board, to x: Double) async throws {
        let retry = try #require(board.coordinator.document["retry"])
        let elements = ElementMapping.render([retry]).map { rendered -> IslandElement in
            IslandElement(id: rendered.id, type: rendered.type,
                          x: rendered.type == "rectangle" ? x : rendered.x, y: rendered.y,
                          width: rendered.width, height: rendered.height, text: rendered.text,
                          customData: ["id": rendered.customData.id, "kind": rendered.customData.kind,
                                       "author": rendered.customData.author],
                          containerId: rendered.containerId)
        }
        await board.coordinator.handleIslandChange(elements: elements, appStateVersion: 2)
    }

    private static func json(_ value: Any) throws -> String {
        String(data: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), encoding: .utf8)!
    }

    // MARK: - The owner's example

    @Test("You moved Retry after Fail: in the change log, the voice prompt and Jev's state, kept until the topic changes")
    func ownersExampleEndToEnd() async throws {
        let board = try Board(objects: Self.flow())
        await board.turn("What do you think of the flow now?")
        try await Self.dragRetry(on: board, to: 640)

        // The next turn starts: the narration is flushed into the change log.
        await board.turn("Why is Retry after Fail there?")
        let record = board.provider.record(for: board.id)
        #expect(record.changes.events.map(ChangeLog.sentence(for:)) == ["You moved Retry after Fail."])

        let prompt = try VoiceContext(store: FactStore(directory: Self.tempDirectory()))
            .assemble(sessionID: "s1", boardContext: record).prompt
        #expect(prompt.contains("You moved Retry after Fail."))
        #expect(prompt.contains("Retry (retry), node"))

        let input = VoiceTurnRoutingInput(utterance: "Why is Retry after Fail there?", messages: record.conversation.turns,
                                          availableContext: prompt)
        let state = VoiceTurnAnswers.turnState(input, board: record)
        #expect(state["available_canvas_and_memory_context"] as? String == prompt)
        // Owner's ruling (7 Oct): the early call gets the same context and board.
        let early = VoiceTurnAnswers.addingBoard(VoiceTurnAnswers.earlyState(input), input, board: record)
        #expect(early["available_canvas_and_memory_context"] as? String == prompt)
        #expect(early["board"] != nil)
        #expect(state["user_utterance"] as? String == "Why is Retry after Fail there?")
        let board_ = try Self.json(try #require(state["board"]))
        #expect(board_.contains("\"relatedLabel\":\"Fail\""))
        #expect(board_.contains("\"what\":\"moved\""))
        #expect(board_.contains("\"who\":\"user\""))

        // Three minutes later, on the same topic, it is still there.
        await board.turn("And what happens on the second attempt?")
        let later = board.provider.record(for: board.id, now: Date().addingTimeInterval(180))
        #expect(later.changes.events.map(ChangeLog.sentence(for:)) == ["You moved Retry after Fail."])

        // A new topic clears it.
        await board.turn("Let's plan the quarterly marketing budget for the conference")
        #expect(board.provider.record(for: board.id).changes.events.isEmpty)
        #expect(board.provider.record(for: board.id).conversation.topic
                == "Let's plan the quarterly marketing budget for the conference")
    }

    @Test("the voice prompt carries a document's Markdown")
    func documentMarkdownInVoicePrompt() {
        let editable = EditableDocument(kindID: "brief", title: "Offline sync",
            blocks: [EditableBlock(id: "b-1", kind: .heading, markdown: "## Task"),
                     EditableBlock(id: "b-2", kind: .paragraph, markdown: "Let a board work offline.")])
        let object = CanvasObject(id: "doc-1", kind: .island, frame: .init(x: 0, y: 0, width: 560, height: 480),
                                  label: "Offline sync", author: .model,
                                  island: .init(minimized: false, islandType: "document", editable: editable))
        let record = BoardContext(builtAt: Date(timeIntervalSince1970: 1),
                                  board: BoardContextBuilder.board(objects: [object], provenance: [:]))
        #expect(BoardContextViews.voicePromptSection(record)
                .contains("Document \"Offline sync\" (Brief), island doc-1, version 1:\n## Task\n\nLet a board work offline."))
    }

    private func documentObject(_ id: String, title: String, markdown: String,
                                minimized: Bool = false) -> CanvasObject {
        let editable = EditableDocument(kindID: "note", title: title,
                                        blocks: [EditableBlock(id: "b-\(id)", kind: .paragraph, markdown: markdown)])
        return CanvasObject(id: id, kind: .island, frame: .init(x: 0, y: 0, width: 560, height: 480),
                            label: title, author: .model,
                            island: .init(minimized: minimized, islandType: "document", editable: editable))
    }

    private func voiceSection(_ objects: [CanvasObject], editing: String? = nil) -> String {
        BoardContextViews.voicePromptSection(BoardContext(
            builtAt: Date(timeIntervalSince1970: 1),
            board: BoardContextBuilder.board(objects: objects, provenance: [:], editingSurface: editing)))
    }

    @Test("a minimized document gets only its title line")
    func minimizedDocumentTitleOnly() {
        let section = voiceSection([documentObject("doc-a", title: "Open", markdown: "Shown text."),
                                    documentObject("doc-b", title: "Folded", markdown: "Hidden text.", minimized: true)])
        #expect(section.contains("Document \"Open\" (Note), island doc-a, version 1:\nShown text."))
        #expect(section.contains("Document \"Folded\" (Note), island doc-b, version 1 (text not shown)"))
        #expect(!section.contains("Hidden text."))
    }

    @Test("with two documents on screen, the one being edited comes first")
    func editTargetFirst() throws {
        let objects = [documentObject("doc-a", title: "First by id", markdown: "A."),
                       documentObject("doc-b", title: "Focused", markdown: "B.")]
        let section = voiceSection(objects, editing: "doc-b")
        let focused = try #require(section.range(of: "Document \"Focused\""))
        let other = try #require(section.range(of: "Document \"First by id\""))
        #expect(focused.lowerBound < other.lowerBound)
    }

    @Test("the documents' Markdown stays within the 6000-character budget")
    func documentBudget() {
        let long = String(repeating: "word ", count: 700)   // 3500 characters
        let section = voiceSection(["doc-a", "doc-b", "doc-c"].map { documentObject($0, title: $0, markdown: long) })
        let shown = section.components(separatedBy: "word ").count - 1
        #expect(shown * 5 <= BoardContextViews.voiceDocumentBudget)
        #expect(section.contains("Document \"doc-c\" (Note), island doc-c, version 1 (text not shown)"))
    }

    @Test("a clipped document ends with the clip marker")
    func clipMarker() {
        let long = String(repeating: "x", count: 3500)
        let section = voiceSection([documentObject("doc-a", title: "Long", markdown: long)])
        #expect(section.hasSuffix("… (clipped, 3500 characters total)"))
        let body = section.components(separatedBy: "version 1:\n").last ?? ""
        #expect(body.count <= BoardContextViews.voiceDocumentCharacters)
    }

    @Test("a collaboration write is authored by collaboration in the record and its changes")
    func collaborationWriteIsAuthoredByCollaboration() throws {
        let board = try Board(objects: Self.flow())
        let check = Self.node("check", "Check card", x: 600)
        board.coordinator.applyModelWrite(CanvasWrite(op: .create(check), baseRevision: nil, author: .model,
                                                      journalAuthor: CollaborationRunner.journalAuthor))
        let record = board.provider.record(for: board.id)
        #expect(record.board["check"]?.author == .collaboration)
        #expect(record.board["fail"]?.author == .voiceLegacy)
        #expect(record.changes.events.map(\.who) == [.collaboration])
        #expect(record.changes.events.map(ChangeLog.sentence(for:)) == ["I added Check card."])
    }

    @Test("the island author view includes the files in play the retriever reported")
    func authorViewIncludesFilesInPlay() async throws {
        let board = try Board(objects: [])
        let file = BoardFile(sourceID: "doc:docs/retry.md", path: "docs/retry.md", title: "Retry policy",
                             kind: .doc, date: Date(timeIntervalSince1970: 0), text: "Three attempts, then fail.",
                             whole: true)
        let retriever = BoardContextObservingRetriever(base: StubRetriever(), provider: board.provider,
                                                       boardID: board.id)
        _ = await retriever.reload([file])
        let view = BoardContextViews.authorView(board.provider.record(for: board.id))
        #expect(view.facts.contains { $0.source == "docs/retry.md" && $0.text == "Three attempts, then fail." })

        // The router's file call names the files by id; their text is kept.
        board.provider.setFilesInPlay(ids: [(id: "doc:docs/retry.md", path: "docs/retry.md", title: "Retry policy")],
                                      for: board.id)
        let again = BoardContextViews.authorView(board.provider.record(for: board.id))
        #expect(again.facts.map(\.text) == ["Three attempts, then fail."])
    }

    @Test("a moved object sits after its upstream neighbour, else the nearest object left of or above it")
    func movedAfterRule() {
        let objects = [Self.node("a", "A", x: 0), Self.node("b", "B", x: 200), Self.node("c", "C", x: 400),
                       CanvasObject(id: "edge:a->c", kind: .edge, frame: .zero, author: .model,
                                    edge: .init(from: "a", to: "c"))]
        #expect(BoardContextMirror.movedAfter("c", in: objects) == "A")
        #expect(BoardContextMirror.movedAfter("b", in: objects) == "A")
        #expect(BoardContextMirror.movedAfter("a", in: objects) == nil)
    }

    private struct StubRetriever: BoardRetrieving {
        func retrieve(query: String) async throws -> [BoardPassage] { [] }
        func files(for passages: [BoardPassage]) async -> [BoardFile] { [] }
        func reload(_ files: [BoardFile]) async -> [String: BoardFile?] { [:] }
    }

    static func tempDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("board-context-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
