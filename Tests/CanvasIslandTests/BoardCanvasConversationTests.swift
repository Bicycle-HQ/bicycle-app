import Foundation
import Testing
@testable import Base
@testable import Stage

// VOI-28, the generative-UI ticket — T5: the coordinator's conversation API
// (`BoardCanvasCoordinator+Conversation`). Same harness shape
// `BoardCanvasCoordinatorTests` uses — in-memory journal events, a journal
// collector, and a `(islandID, message)` collector standing in for the page
// transport — because this API is exercised through the exact same seams,
// never through WebKit or SQLite.

// MARK: - Recorders

/// Collects every journal event the coordinator appends, in order.
@MainActor
private final class EventLog {
    private(set) var collected: [JournalEvent] = []
    func append(_ event: JournalEvent) { collected.append(event) }
}

/// Collects every `(islandID, message)` pair the coordinator's host models
/// hand the (fake) page transport — the two-argument `sendToPage`.
@MainActor
private final class SentLog {
    private(set) var collected: [(id: String, message: IslandOutbound)] = []
    func append(_ id: String, _ message: IslandOutbound) {
        collected.append((id: id, message: message))
    }
}

/// A clock that never fires on its own — narration is not what this suite is
/// about, and a manual clock keeps every test deterministic (VOI-30).
private final class NeverFiresClock: DeltaCoalescerClock, @unchecked Sendable {
    func now() async -> TimeInterval { 0 }
    func scheduleFlush(deadline: TimeInterval, action: @escaping @Sendable () async -> Void) async {}
}

@MainActor
private func makeCoordinator(events: [JournalEvent] = []) -> (BoardCanvasCoordinator, EventLog, SentLog) {
    let eventLog = EventLog()
    let sentLog = SentLog()
    let coordinator = BoardCanvasCoordinator(
        boardID: UUID(),
        sessionID: "sess-1",
        events: events,
        appendEvent: { eventLog.append($0) },
        narrationSink: { _ in },
        sendToPage: { id, message in sentLog.append(id, message) },
        clock: NeverFiresClock()
    )
    return (coordinator, eventLog, sentLog)
}

// MARK: - Tests

@Suite("BoardCanvasCoordinator+Conversation")
struct BoardCanvasConversationTests {

    @Test("mint, edge, document update and minimize are journaled and replay byte for byte")
    @MainActor
    func journaledRoundTrip() {
        let (coordinator, events, _) = makeCoordinator()

        _ = coordinator.mintIsland(
            id: "working-1", type: "openui", title: "Working: lookup",
            document: IslandDocument(source: .activity(runID: UUID())), parentIslandID: nil
        )
        _ = coordinator.mintIsland(
            id: "answer-1", type: "openui", title: "Answer",
            document: IslandDocument(source: .authored(jobID: UUID(), model: "m")), parentIslandID: "working-1"
        )
        _ = coordinator.addConversationEdge(from: "working-1", to: "answer-1", label: "how does the lookup lane work?")
        _ = coordinator.updateDocument(islandID: "answer-1", journal: true) {
            $0.text = "root = Card([])"
            $0.status = .complete
            $0.spoken = "done"
        }
        _ = coordinator.setMinimized(islandID: "working-1", true)

        let replayed = CanvasReplay.state(from: events.collected).objects
        #expect(replayed["answer-1"]?.island?.document?.text == "root = Card([])")
        #expect(replayed["answer-1"]?.island?.document?.parentIslandID == "working-1")
        #expect(replayed["edge-working-1-answer-1"]?.edge?.edgeLabel == "how does the lookup lane work?")
        #expect(replayed["working-1"]?.island?.minimized == true)
        #expect(replayed["answer-1"]!.frame.minX >= replayed["working-1"]!.frame.maxX + IslandPlacer.gap)
    }

    /// Beat 6, after the owner's "merge them" ruling: the combined document —
    /// the folded timeline plus the authored answer, in ONE island — replays
    /// from the journal, and so does the title the answer gave it. It does,
    /// because a combined document is still just the island's `text` and a
    /// title is still just the object's label; nothing about the merge needs
    /// a new journal shape. This test is what says so.
    @Test("a combined document — folded timeline plus authored answer — replays with its new title")
    @MainActor
    func combinedDocumentReplays() {
        let (coordinator, events, _) = makeCoordinator()

        _ = coordinator.mintIsland(
            id: "question-1", type: "openui", title: "Question",
            document: IslandDocument(source: .authored(jobID: UUID(), model: "m")), parentIslandID: nil
        )
        let runID = UUID()
        _ = coordinator.mintIsland(
            id: "working-1", type: "openui", title: "Working: why is VOI-55 stubbed?",
            document: IslandDocument(source: .activity(runID: runID)), parentIslandID: "question-1"
        )
        _ = coordinator.addConversationEdge(from: "question-1", to: "working-1", label: "why is VOI-55 stubbed?")

        let combined = """
        root = Card([w_fold, header])
        header = CardHeader("VOI-55 is a skeleton", "Two seams are stubs")
        w_c1 = AccordionItem("w_c1", "Reading LookupRunner.swift · Read", [])
        w_timeline = Accordion([w_c1])
        w_worked = AccordionItem("w_worked", "Worked for 48 s · 1 step", [w_timeline])
        w_fold = Accordion([w_worked])
        """
        _ = coordinator.updateDocument(islandID: "working-1", journal: true, title: "VOI-55 is a skeleton") {
            $0.text = combined
            $0.status = .complete
            $0.spoken = "Two seams are stubs."
        }

        let replayed = CanvasReplay.state(from: events.collected).objects
        #expect(replayed["working-1"]?.island?.document?.text == combined)
        #expect(replayed["working-1"]?.label == "VOI-55 is a skeleton")
        #expect(replayed["working-1"]?.island?.document?.source == .activity(runID: runID),
                "the island is still the run's — merging the answer in changes nothing about who owns it")
        #expect(replayed["working-1"]?.island?.document?.status == .complete)
        #expect(replayed["edge-question-1-working-1"]?.edge?.edgeLabel == "why is VOI-55 stubbed?",
                "the one arrow, the one the question already drew")
        #expect(replayed.values.filter { $0.kind == .edge }.count == 1)
    }

    @Test("mid-stream text is pushed to the page but not journaled; completion journals once")
    @MainActor
    func streamingIsUnjournaled() {
        let (coordinator, events, sent) = makeCoordinator()

        _ = coordinator.mintIsland(
            id: "answer-1", type: "openui", title: "Answer",
            document: IslandDocument(source: .authored(jobID: UUID(), model: "m")), parentIslandID: nil
        )
        let before = events.collected.count
        let host = coordinator.host(for: "answer-1")
        host.handle(inbound: .unknown(type: "ready", raw: Data()))

        _ = coordinator.updateDocument(islandID: "answer-1", journal: false) { $0.text += "root = Card([t])\n" }
        _ = coordinator.updateDocument(islandID: "answer-1", journal: false) { $0.text += "t = TextContent(\"x\")\n" }

        #expect(events.collected.count == before)
        #expect(sent.collected.last?.id == "answer-1")
        #expect(sent.collected.suffix(2).map(\.message) == [.setDocument(
            text: "root = Card([t])\nt = TextContent(\"x\")\n", streaming: true
        ), .setScenarioValues(states: [])])

        _ = coordinator.updateDocument(islandID: "answer-1", journal: true) { $0.status = .complete }

        #expect(events.collected.count == before + 1)
        #expect(sent.collected.suffix(2).map(\.message) == [.setDocument(
            text: "root = Card([t])\nt = TextContent(\"x\")\n", streaming: false
        ), .setScenarioValues(states: [])])
    }

    @Test("a conversation edge is not rendered into the sketch scene")
    @MainActor
    func edgeStaysOffSketch() throws {
        let (coordinator, _, sent) = makeCoordinator()

        _ = coordinator.mintIsland(
            id: "working-1", type: "openui", title: "Working",
            document: IslandDocument(source: .activity(runID: UUID())), parentIslandID: nil
        )
        _ = coordinator.mintIsland(
            id: "answer-1", type: "openui", title: "Answer",
            document: IslandDocument(source: .authored(jobID: UUID(), model: "m")), parentIslandID: "working-1"
        )
        _ = coordinator.addConversationEdge(from: "working-1", to: "answer-1", label: "why?")

        // The sketch's own `ready` is what triggers `pushScene` — see
        // `host(for:)`'s `.scene` arm.
        coordinator.islandHost.handle(inbound: .unknown(type: "ready", raw: Data()))

        let pushed = try #require(sent.collected.last { $0.id == coordinator.sketchIslandID })
        guard case let .updateScene(elementsJSON, _) = pushed.message else {
            Issue.record("expected an updateScene push, got \(pushed.message)")
            return
        }
        let elements = try #require(
            (try JSONSerialization.jsonObject(with: Data(elementsJSON.utf8))) as? [[String: Any]]
        )
        #expect(!elements.contains { $0["id"] as? String == "edge-working-1-answer-1" })
    }

    @Test("a page action reaches onIslandAction with the island id")
    @MainActor
    func actionRouting() {
        let (coordinator, _, _) = makeCoordinator()
        _ = coordinator.mintIsland(
            id: "answer-1", type: "openui", title: "Answer",
            document: IslandDocument(source: .authored(jobID: UUID(), model: "m")), parentIslandID: nil
        )

        var seen: [(String, IslandAction)] = []
        coordinator.onIslandAction = { seen.append(($0, $1)) }

        coordinator.host(for: "answer-1").handle(inbound: .action(actionType: "ToAssistant", paramsJSON: "{}", message: "why:s1"))

        #expect(seen.first?.0 == "answer-1")
        #expect(seen.first?.1.message == "why:s1")
        #expect(seen.first?.1.actionType == "ToAssistant")
    }

    /// Bug 2: a render error the page reports is the only evidence a figure
    /// came out wrong, and until now the coordinator traced it and dropped
    /// it. The owner of the coordinator is what turns it into a retry.
    @Test("a documentError from an island reaches onRenderErrors with the island id")
    @MainActor
    func documentErrorReachesTheCallback() {
        let (coordinator, _, _) = makeCoordinator()
        _ = coordinator.mintIsland(
            id: "working-1", type: "openui", title: "Answer",
            document: IslandDocument(source: .authored(jobID: UUID(), model: "m")), parentIslandID: nil
        )

        var got: [(String, [String])] = []
        coordinator.onRenderErrors = { got.append(($0, $1)) }

        coordinator.host(for: "working-1")
            .handle(inbound: .documentError(errors: ["fig: x — no node named y"]))

        #expect(got.count == 1)
        #expect(got.first?.0 == "working-1")
        #expect(got.first?.1 == ["fig: x — no node named y"])
    }

    // MARK: - VOI-99: an edge means "related to", not "asked after"
    //
    // The owner's ruling, 2026-09-08. An arrow between two islands is a
    // CLAIM that they are related, and the old rule made that claim on
    // nothing but recency: in `/tmp/canvas-v31.log` a look-up about Linear
    // tickets got an arrow from a look-up about an India data-centre deal
    // purely because that was the last island minted. Four rules now, and
    // the one that fired is named so a trace can say why.

    /// A click is related BY CONSTRUCTION — the person pointed at the island
    /// they are asking about — so it wins even over focus, and it must not
    /// depend on focus: the click that becomes a turn is made inside the
    /// island's own page, which is not the gesture that focuses it.
    @Test("the parent rule: a click parents to the island that was clicked")
    @MainActor
    func parentRuleClick() {
        let (coordinator, _, _) = makeCoordinator()
        _ = coordinator.mintIsland(id: "working-1", type: "openui", title: "W", document: nil, parentIslandID: nil)
        _ = coordinator.mintIsland(id: "answer-1", type: "openui", title: "A", document: nil, parentIslandID: "working-1")

        let decided = coordinator.parentForNewWorkingIsland(
            clickedIslandID: "working-1")
        #expect(decided.parent == "working-1")
        #expect(decided.rule == .click)
    }

    /// VOI-227: focus is where the trackpad goes, and the camera moves on its
    /// own after an answer. Neither says the next question is about that
    /// island, so neither may parent it. In v69 a camera move after an answer
    /// gave the next unrelated run that island as its parent and an arrow.
    @Test("the parent rule: a captured or shown island is not a parent")
    @MainActor
    func parentRuleIgnoresFocusAndCamera() {
        let (coordinator, _, _) = makeCoordinator()
        _ = coordinator.mintIsland(id: "working-1", type: "openui", title: "W", document: nil, parentIslandID: nil)
        _ = coordinator.mintIsland(id: "answer-1", type: "openui", title: "A", document: nil, parentIslandID: "working-1")

        coordinator.canvas.capture("working-1")
        let captured = coordinator.parentForNewWorkingIsland(clickedIslandID: nil)
        #expect(captured.parent == nil)
        #expect(captured.rule == .none)

        coordinator.canvas.unfocus()
        coordinator.canvas.show(Address(surface: "answer-1"))
        #expect(coordinator.canvas.focusedIslandID == nil, "moving the view takes no input")
        let shown = coordinator.parentForNewWorkingIsland(clickedIslandID: nil)
        #expect(shown.parent == nil, "a camera move followed by an unrelated question draws no arrow")
    }

    /// VOI-227: a show for a block can only land once the document holding
    /// that block is on the page, so it goes out after the document, never
    /// before it — including when both wait in the queue for `ready`.
    @Test("a show for a block is sent after the document it points into")
    @MainActor
    func showIsQueuedAfterTheDocument() throws {
        let (coordinator, _, sent) = makeCoordinator()
        _ = coordinator.mintIsland(
            id: "answer-1", type: "openui", title: "A",
            document: IslandDocument(text: "root = Card([p1])\np1 = Prose(\"one\")", status: .complete,
                                     source: .authored(jobID: UUID(), model: "m")),
            parentIslandID: nil
        )
        let host = coordinator.host(for: "answer-1")
        coordinator.updateDocument(islandID: "answer-1", journal: true) {
            $0.text = "root = Card([p1, p2])\np1 = Prose(\"one\")\np2 = Prose(\"two\")"
        }
        #expect(coordinator.canvas.show(Address(surface: "answer-1", part: "p2")))
        #expect(coordinator.canvas.focusedIslandID == nil)

        host.handle(inbound: .unknown(type: "ready", raw: Data()))
        let messages = sent.collected.filter { $0.id == "answer-1" }.map(\.message)
        let document = messages.firstIndex { if case .setDocument = $0 { true } else { false } }
        let show = messages.firstIndex(of: .show(blockID: "p2", emphasis: .highlight))
        #expect(document != nil)
        #expect(show != nil)
        if let document, let show { #expect(document < show) }

        let data = try JSONEncoder().encode(IslandOutbound.show(blockID: "p2", emphasis: .pulse))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["type"] as? String == "show")
        #expect(object["blockID"] as? String == "p2")
        #expect(object["emphasis"] as? String == "pulse")
    }

    /// The whole point of the ticket: two unrelated questions in a row, with
    /// nothing focused and no claim made, produce two islands and NO edge.
    @Test("the parent rule: nothing focused and nothing claimed is no parent and no edge")
    @MainActor
    func parentRuleNone() {
        let (coordinator, _, _) = makeCoordinator()
        #expect(coordinator.parentForNewWorkingIsland(clickedIslandID: nil).parent == nil)

        _ = coordinator.mintIsland(id: "working-1", type: "openui", title: "W", document: nil, parentIslandID: nil)
        _ = coordinator.mintIsland(id: "answer-1", type: "openui", title: "A", document: nil, parentIslandID: "working-1")

        let decided = coordinator.parentForNewWorkingIsland(clickedIslandID: nil)
        #expect(decided.parent == nil, "recency is not relatedness")
        #expect(decided.rule == .none)
    }

    /// A clicked island that has since been removed cannot be a parent —
    /// an edge to an id the document no longer holds is a dangling
    /// reference the edge layer would draw pointing at nothing.
    @Test("the parent rule: a clicked island that is gone falls through to the other rules")
    @MainActor
    func parentRuleClickOnAMissingIsland() {
        let (coordinator, _, _) = makeCoordinator()
        _ = coordinator.mintIsland(id: "answer-1", type: "openui", title: "A", document: nil, parentIslandID: nil)

        #expect(coordinator.parentForNewWorkingIsland(clickedIslandID: "gone-1").rule == .none)
    }

    @Test("a document island's page gets the current document on ready, streaming flag from its status")
    @MainActor
    func documentOnReady() {
        let (coordinator, _, sent) = makeCoordinator()

        var document = IslandDocument(source: .authored(jobID: UUID(), model: "m"))
        document.text = "root = Card([])"
        document.status = .complete
        _ = coordinator.mintIsland(
            id: "answer-1", type: "openui", title: "Answer",
            document: document, parentIslandID: nil
        )

        coordinator.host(for: "answer-1").handle(inbound: .unknown(type: "ready", raw: Data()))

        #expect(sent.collected.last?.id == "answer-1")
        #expect(sent.collected.suffix(2).map(\.message) == [
            .setDocument(text: "root = Card([])", streaming: false), .setScenarioValues(states: [])
        ])
    }

    // MARK: - Edge labels (VOI-96: a label is one line, never the whole brief)

    @Test("edgeLabel keeps the first sentence, keeps a question, collapses whitespace and caps with an ellipsis")
    @MainActor
    func edgeLabelShortensABrief() {
        // A short question already IS a label: nothing is cut, and the
        // question mark stays, because it is what makes the arrow read as
        // the thing that was asked.
        #expect(BoardCanvasCoordinator.edgeLabel(for: "why does it start cold?") == "why does it start cold?")

        // The first sentence is the label. Everything a brief adds after it
        // is instruction for the agent, not a caption for an arrow.
        #expect(
            BoardCanvasCoordinator.edgeLabel(
                for: "Find the ticket about window size. Do not modify files. Report back."
            ) == "Find the ticket about window size."
        )

        // A brief is written for a prompt, so its line breaks and runs of
        // spaces would otherwise become the pill's.
        #expect(
            BoardCanvasCoordinator.edgeLabel(for: "  why   is\n\nVOI-55  stubbed?  ") == "why is VOI-55 stubbed?"
        )

        // No sentence at all, just length: cut at a word boundary, ellipsis
        // for the part that is not shown.
        let capped = BoardCanvasCoordinator.edgeLabel(for: String(repeating: "island ", count: 60))
        #expect(capped.count <= BoardCanvasCoordinator.maxEdgeLabelLength)
        #expect(capped.hasSuffix("…"))
        #expect(capped.hasPrefix("island island"))

        #expect(BoardCanvasCoordinator.edgeLabel(for: "   ").isEmpty)
    }

    @Test("a 400-character brief is capped before it is journaled, so the drawn label is the replayed one")
    @MainActor
    func longBriefIsCappedOnTheEdge() {
        let (coordinator, events, _) = makeCoordinator()

        _ = coordinator.mintIsland(id: "working-1", type: "openui", title: "W", document: nil, parentIslandID: nil)
        _ = coordinator.mintIsland(id: "answer-1", type: "openui", title: "A", document: nil, parentIslandID: "working-1")

        let brief = "Search the repository and project issue/ticket data for any ticket concerning"
            + " maximizing, resizing, or changing the Island window size. "
            + String(repeating: "Do not modify files. ", count: 13)
        #expect(brief.count >= 400)

        _ = coordinator.addConversationEdge(from: "working-1", to: "answer-1", label: brief)

        let label = coordinator.document["edge-working-1-answer-1"]?.edge?.edgeLabel
        #expect(label?.count ?? .max <= BoardCanvasCoordinator.maxEdgeLabelLength)
        #expect(label?.hasSuffix("…") == true)
        #expect(label?.hasPrefix("Search the repository") == true)
        // The capped label has to be the JOURNALED one: the canvas draws the
        // document, and the document is whatever a replay rebuilds.
        let replayed = CanvasReplay.state(from: events.collected).objects
        #expect(replayed["edge-working-1-answer-1"]?.edge?.edgeLabel == label)
    }

    @Test("a label already short enough is stored exactly as it was given")
    @MainActor
    func shortLabelIsUntouched() {
        let (coordinator, _, _) = makeCoordinator()

        _ = coordinator.mintIsland(id: "working-1", type: "openui", title: "W", document: nil, parentIslandID: nil)
        _ = coordinator.mintIsland(id: "answer-1", type: "openui", title: "A", document: nil, parentIslandID: "working-1")
        _ = coordinator.addConversationEdge(from: "working-1", to: "answer-1", label: "why does IslandPlacer fall back?")

        #expect(
            coordinator.document["edge-working-1-answer-1"]?.edge?.edgeLabel == "why does IslandPlacer fall back?"
        )
    }

    // MARK: - Removal (VOI-28: an island can be removed from the board)

    @Test("removing an island deletes its object and journals the deletion, so replay agrees")
    @MainActor
    func removeIslandIsJournaled() {
        let (coordinator, events, _) = makeCoordinator()

        _ = coordinator.mintIsland(
            id: "answer-1", type: "openui", title: "Answer",
            document: IslandDocument(source: .authored(jobID: UUID(), model: "m")), parentIslandID: nil
        )
        #expect(coordinator.document["answer-1"] != nil)

        _ = coordinator.removeIsland(islandID: "answer-1")

        #expect(coordinator.document["answer-1"] == nil)
        #expect(coordinator.canvas.islands.contains { $0.id == "answer-1" } == false)
        // The whole point: the journal, replayed from scratch, agrees.
        let replayed = CanvasReplay.state(from: events.collected).objects
        #expect(replayed["answer-1"] == nil)
    }

    @Test("removing an island removes every edge that touched it, and orphans its children")
    @MainActor
    func removeIslandCleansEdges() {
        let (coordinator, events, _) = makeCoordinator()

        _ = coordinator.mintIsland(id: "working-1", type: "openui", title: "W", document: nil, parentIslandID: nil)
        _ = coordinator.mintIsland(id: "answer-1", type: "openui", title: "A", document: nil, parentIslandID: "working-1")
        _ = coordinator.addConversationEdge(from: "working-1", to: "answer-1", label: "why?")

        _ = coordinator.removeIsland(islandID: "working-1")

        let replayed = CanvasReplay.state(from: events.collected).objects
        #expect(replayed["edge-working-1-answer-1"] == nil)
        // The child is ORPHANED, never cascaded: an answer island is work of
        // its own, and one click must not take a subtree with it.
        #expect(replayed["answer-1"] != nil)
        #expect(coordinator.conversationEdges().isEmpty)
        #expect(coordinator.document["answer-1"] != nil)
    }

    @Test("removing an island frees its host, and a later ask mints a fresh one")
    @MainActor
    func removeIslandFreesHost() {
        let (coordinator, _, _) = makeCoordinator()

        _ = coordinator.mintIsland(id: "answer-1", type: "openui", title: "A", document: nil, parentIslandID: nil)
        let host = coordinator.host(for: "answer-1")
        #expect(coordinator.hosts.existingHost(for: "answer-1") === host)

        _ = coordinator.removeIsland(islandID: "answer-1")

        #expect(coordinator.hosts.existingHost(for: "answer-1") == nil)
        #expect(coordinator.hosts.islandIDs.contains("answer-1") == false)
    }

    @Test("a default island cannot be removed — nothing is journaled and it stays on the board")
    @MainActor
    func defaultIslandsAreNotRemovable() {
        let (coordinator, events, _) = makeCoordinator()

        let sketch = coordinator.sketchIslandID
        #expect(coordinator.canRemoveIsland(sketch) == false)
        #expect(coordinator.canRemoveIsland("island-activity") == false)
        _ = coordinator.mintIsland(id: "answer-1", type: "openui", title: "A", document: nil, parentIslandID: nil)
        #expect(coordinator.canRemoveIsland("answer-1") == true)

        let before = events.collected.count
        _ = coordinator.removeIsland(islandID: sketch)

        #expect(events.collected.count == before)
        #expect(coordinator.document[sketch] != nil)
    }

    // MARK: - Hidden objects (VOI-44: collapse hides a subtree)

    /// A collapsed subtree is still in the document — that is what lets a
    /// later expand bring back the same ids — so the flag that hides it has
    /// to survive the journal like every other field.
    @Test("a hidden object is journaled hidden and replays hidden")
    @MainActor
    func hiddenSurvivesReplay() {
        let (coordinator, events, _) = makeCoordinator()

        let auth = CanvasObject(id: "auth", kind: .node, frame: BoardRect(x: 0, y: 0, width: 100, height: 40),
                                label: "AuthService", author: .model)
        let child = CanvasObject(id: "auth/signIn", kind: .node,
                                 frame: BoardRect(x: 10, y: 10, width: 60, height: 20),
                                 label: "signIn", author: .model, parentID: "auth", hidden: true)
        _ = coordinator.applyModelWriteBatch([
            CanvasWrite(op: .create(auth), baseRevision: nil, author: .model),
            CanvasWrite(op: .create(child), baseRevision: nil, author: .model),
        ])

        let replayed = CanvasReplay.state(from: events.collected).objects
        #expect(replayed["auth/signIn"]?.hidden == true)
        #expect(replayed["auth"]?.hidden == false, "a visible object carries no flag and replays visible")
    }

    @Test("a hidden object, and any edge that touches one, is left out of the pushed scene")
    @MainActor
    func hiddenObjectsAreNotPushed() throws {
        let (coordinator, _, sent) = makeCoordinator()

        let auth = CanvasObject(id: "auth", kind: .node, frame: BoardRect(x: 0, y: 0, width: 100, height: 40),
                                label: "AuthService", author: .model)
        let child = CanvasObject(id: "auth/signIn", kind: .node,
                                 frame: BoardRect(x: 10, y: 10, width: 60, height: 20),
                                 label: "signIn", author: .model, parentID: "auth", hidden: true)
        let edge = CanvasObject(id: "edge:auth->auth/signIn", kind: .edge, frame: .zero, author: .model,
                                edge: .init(from: "auth", to: "auth/signIn", edgeLabel: nil))
        _ = coordinator.applyModelWriteBatch([
            CanvasWrite(op: .create(auth), baseRevision: nil, author: .model),
            CanvasWrite(op: .create(child), baseRevision: nil, author: .model),
            CanvasWrite(op: .create(edge), baseRevision: nil, author: .model),
        ])
        coordinator.islandHost.handle(inbound: .unknown(type: "ready", raw: Data()))

        let pushed = try #require(sent.collected.last { $0.id == coordinator.sketchIslandID })
        guard case let .updateScene(elementsJSON, _) = pushed.message else {
            Issue.record("expected an updateScene push, got \(pushed.message)")
            return
        }
        let ids = try #require(
            (try JSONSerialization.jsonObject(with: Data(elementsJSON.utf8))) as? [[String: Any]]
        ).compactMap { $0["id"] as? String }
        #expect(ids.contains { $0.hasPrefix("auth") && !$0.contains("signIn") }, "the parent is still drawn")
        #expect(!ids.contains { $0.contains("signIn") }, "the hidden child is not")
        #expect(!ids.contains { $0.hasPrefix("edge:") }, "nor the edge that reaches into it")
        // …and the document still holds both, so a later expand restores them.
        #expect(coordinator.document["auth/signIn"] != nil)
        #expect(coordinator.document["edge:auth->auth/signIn"] != nil)
    }

    @Test("a removed island stays gone across a reopen from the journal")
    @MainActor
    func removalSurvivesReopen() {
        let (coordinator, events, _) = makeCoordinator()

        _ = coordinator.mintIsland(id: "answer-1", type: "openui", title: "A", document: nil, parentIslandID: nil)
        _ = coordinator.removeIsland(islandID: "answer-1")

        let (reopened, _, _) = makeCoordinator(events: events.collected)
        #expect(reopened.document["answer-1"] == nil)
        #expect(reopened.conversationIslands().isEmpty)
        // The board still has the islands it cannot live without.
        #expect(reopened.document[reopened.sketchIslandID] != nil)
    }
}
