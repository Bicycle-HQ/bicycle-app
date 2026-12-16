import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase

/// The central record: one per board, built once per turn, read by the
/// voice, Jev, the author and the collaboration model.
struct BoardContextTests {

    private let start = Date(timeIntervalSince1970: 2_000_000)
    private let boardID = UUID()

    private func node(_ id: String, _ label: String, x: Double, author: CanvasObject.Author) -> CanvasObject {
        CanvasObject(id: id, kind: .node, frame: BoardRect(x: x, y: 0, width: 100, height: 40), label: label,
                     author: author)
    }

    private func journal(_ kind: (CanvasEventPayload) -> JournalEvent.Kind, _ id: String, _ author: String,
                         at seconds: TimeInterval) -> JournalEvent {
        JournalEvent(at: start.addingTimeInterval(seconds), sessionID: "s", boardID: boardID,
                     kind: kind(CanvasEventPayload(objectID: id, objectJSON: "{}", revision: 1, author: author)))
    }

    /// Fail and Retry drawn by the collaboration model, an island by the
    /// author, a note by the person, and an old voice-drawn node whose
    /// journal row says only "model".
    private var objects: [CanvasObject] {
        [
            node("n1", "Fail", x: 0, author: .model),
            node("n2", "Retry", x: 200, author: .user),
            CanvasObject(id: "e1", kind: .edge, frame: .zero, author: .model,
                         edge: .init(from: "n1", to: "n2", edgeLabel: "timeout")),
            CanvasObject(id: "i1", kind: .island, frame: .zero, label: "Retry policy", author: .model),
            CanvasObject(id: "t1", kind: .note, frame: .zero, label: "ask Sam", author: .user),
            node("v1", "Old step", x: 400, author: .model),
        ]
    }

    private var events: [JournalEvent] {
        [
            journal(JournalEvent.Kind.canvasObjectCreated, "n1", "collaboration", at: 0),
            journal(JournalEvent.Kind.canvasObjectCreated, "n2", "collaboration", at: 1),
            journal(JournalEvent.Kind.canvasObjectCreated, "e1", "collaboration", at: 2),
            journal(JournalEvent.Kind.canvasObjectCreated, "i1", "author", at: 3),
            journal(JournalEvent.Kind.canvasObjectCreated, "t1", "user", at: 4),
            journal(JournalEvent.Kind.canvasObjectCreated, "v1", "model", at: 5),
            // The person moves Retry.
            journal(JournalEvent.Kind.canvasObjectUpdated, "n2", "user", at: 10),
            journal(JournalEvent.Kind.canvasObjectCreated, "gone", "user", at: 11),
            journal(JournalEvent.Kind.canvasObjectDeleted, "gone", "user", at: 12),
        ]
    }

    private func builder(log: ChangeLog, topic: String = "retry flow") -> BoardContextBuilder {
        let objects = objects
        let provenance = BoardContextBuilder.provenance(fromJournal: events)
        let changeEvents = log.events
        return BoardContextBuilder(sources: .init(
            turns: { [ConversationMessage(role: .user, text: "Move retry after fail")] },
            topic: { topic },
            objects: { objects },
            provenance: { provenance },
            changes: { changeEvents },
            filesInPlay: { [BoardFile(sourceID: "f1", path: "Sources/Retry.swift", title: "Retry.swift",
                                      kind: .island, date: Date(timeIntervalSince1970: 0), text: "struct Retry {}",
                                      whole: true)] },
            pastes: { [PastedItem(kind: .link, text: "https://example.com/pr/7")] },
            dispatches: { [PendingDispatch(brief: "Check the retry limit", token: "tok",
                                           dispatchedAt: Date(timeIntervalSince1970: 2_000_000),
                                           transcriptOffset: 0)] }
        ))
    }

    private func movedRetryLog() -> ChangeLog {
        var log = ChangeLog(topic: "retry flow")
        let before = node("n2", "Retry", x: 200, author: .user)
        var after = before
        after.frame.origin.x = 260
        log.record(ChangeLog.event(before: before, after: after, who: .user, at: start.addingTimeInterval(10),
                                   movedAfter: "Fail")!)
        return log
    }

    @Test("each object keeps its creator; a later user edit is lastEditedBy, not the author")
    func authorsPreservedPerObject() throws {
        let record = builder(log: ChangeLog()).build(now: start.addingTimeInterval(20))
        let board = record.board
        #expect(board.objects.map(\.id) == ["e1", "i1", "n1", "n2", "t1", "v1"])
        #expect(board["n1"]?.author == .collaboration)
        #expect(board["e1"]?.author == .collaboration)
        #expect(board["i1"]?.author == .author)
        #expect(board["t1"]?.author == .user)
        // A row that predates the split reads as the old voice draw tool.
        #expect(board["v1"]?.author == .voiceLegacy)

        let retry = try #require(board["n2"])
        #expect(retry.author == .collaboration)
        #expect(retry.lastEditedBy == .user)
        #expect(retry.created == start.addingTimeInterval(1))
        #expect(retry.updated == start.addingTimeInterval(10))
        #expect(retry.connections == [.init(objectID: "n1", label: "Fail", direction: .incoming, edgeLabel: "timeout")])
        #expect(board["gone"] == nil)
    }

    @Test("a collaboration-model write appears with author collaboration")
    func collaborationWrite() throws {
        let created = node("c9", "Give up", x: 600, author: .model)
        let provenance = BoardContextBuilder.provenance(fromJournal: [
            journal(JournalEvent.Kind.canvasObjectCreated, "c9", "collaboration", at: 30),
        ])
        let board = BoardContextBuilder.board(objects: [created], provenance: provenance)
        #expect(board["c9"]?.author == .collaboration)
        #expect(board["c9"]?.lastEditedBy == .collaboration)

        let view = BoardContextViews.collaborationView(BoardContext(builtAt: start, board: board))
        #expect(view.objects.map(\.author) == [.collaboration])
    }

    @Test("the owner's example: the move is in the record, the voice section and Jev, three minutes later, until the topic changes")
    func ownersExample() throws {
        var log = movedRetryLog()

        let atTurn = builder(log: log).build(now: start.addingTimeInterval(11))
        #expect(atTurn.changes.events.map(\.what) == [.moved])
        #expect(BoardContextViews.voicePromptSection(atTurn).contains("You moved Retry after Fail."))

        let state = BoardContextViews.jevState(atTurn)
        #expect(JSONSerialization.isValidJSONObject(state))
        let changes = try #require(state["changes"] as? [[String: Any]])
        #expect(changes.first?["what"] as? String == "moved")
        #expect(changes.first?["label"] as? String == "Retry")
        #expect(changes.first?["relatedLabel"] as? String == "Fail")

        let later = builder(log: log).build(now: start.addingTimeInterval(10 + 180))
        #expect(BoardContextViews.voicePromptSection(later).contains("You moved Retry after Fail."))

        log.topicChanged(to: "pricing")
        let afterTopic = builder(log: log, topic: "pricing").build(now: start.addingTimeInterval(200))
        #expect(afterTopic.changes.events.isEmpty)
        #expect(!BoardContextViews.voicePromptSection(afterTopic).contains("You moved Retry"))
    }

    @Test("the voice section names authors, connections, facts with sources and work")
    func voiceSection() {
        let record = builder(log: ChangeLog()).build(now: start.addingTimeInterval(20))
        let section = BoardContextViews.voicePromptSection(record)
        #expect(section.contains("- Fail (n1), node [the sketch model]; leads to Retry if timeout"))
        #expect(section.contains("- Retry (n2), node [the sketch model] last edited by the user"))
        #expect(section.contains("- Retry policy (i1), island [the island author]"))
        #expect(section.contains("- Retry.swift (Sources/Retry.swift)"))
        #expect(section.contains("Pasted link (https://example.com/pr/7)"))
        #expect(section.contains("- work sent, running: Check the retry limit"))
        #expect(BoardContextViews.voicePromptSection(BoardContext(builtAt: start)).isEmpty)
    }

    @Test("Jev state is JSON-serializable and carries authors and facts with sources")
    func jevState() throws {
        let record = builder(log: movedRetryLog()).build(now: start.addingTimeInterval(20))
        let state = BoardContextViews.jevState(record)
        #expect(JSONSerialization.isValidJSONObject(state))
        _ = try JSONSerialization.data(withJSONObject: state)
        #expect(state["topic"] as? String == "retry flow")
        let board = try #require(state["board"] as? [[String: Any]])
        let retry = try #require(board.first { $0["id"] as? String == "n2" })
        #expect(retry["author"] as? String == "collaboration")
        #expect(retry["lastEditedBy"] as? String == "user")
        let facts = try #require(state["facts"] as? [String: Any])
        let files = try #require(facts["filesInPlay"] as? [[String: Any]])
        #expect(files.first?["source"] as? String == "Sources/Retry.swift")
    }

    @Test("the author view carries facts and turns; the collaboration view leaves islands out")
    func authorAndCollaborationViews() {
        let record = builder(log: movedRetryLog()).build(now: start.addingTimeInterval(20))
        let author = BoardContextViews.authorView(record)
        #expect(author.topic == "retry flow")
        #expect(author.recentTurns.map(\.text) == ["Move retry after fail"])
        #expect(author.facts.map(\.source) == ["Sources/Retry.swift", "https://example.com/pr/7"])

        let collaboration = BoardContextViews.collaborationView(record)
        #expect(!collaboration.objects.contains { $0.kind == "island" })
        #expect(collaboration.changes.count == 1)
    }
}
