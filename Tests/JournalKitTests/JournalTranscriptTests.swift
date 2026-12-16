import Foundation
import Testing
import Base
import Work
@testable import JournalKit

// The transcript fold: every conversation event, oldest first, in one list.

@Suite("Journal transcript fold")
struct JournalTranscriptTests {
    private let board = UUID()
    private var scope: ConversationScope { .board(id: board, sessionID: "s") }

    private func window() -> TurnWindow {
        TurnWindow(transcriptPath: "/tmp/t.jsonl", startOffset: 0, endOffset: 1, rootUUID: "r", promptID: "p")
    }

    @Test("turns, a lookup, a dispatch, a summary and the end fold in id order")
    func foldsEverything() throws {
        let j = try Journal.inMemory()
        let run = UUID()
        try j.recordTurn(scope, speaker: .user, text: "what does the gate do")
        try j.recordTurn(scope, speaker: .canvas, text: "it mints a lookup")
        try j.recordStarted(scope, runID: run, brief: "read the gate", cwd: "/repo",
                            parentSessionID: "s", verb: .claude)
        try j.recordAnswered(scope, runID: run,
                             answer: LookupAnswer(spoken: "it forks the session", detail: "long form"))
        // Through the ledger, so the sent row carries the board.
        try j.recordSent(scope, dispatch: PendingDispatch(brief: "fix the test", token: "tok",
                                                          dispatchedAt: Date(), transcriptOffset: 0,
                                                          boardID: board))
        try j.recordCorrelated(scope, token: "tok", cardID: UUID(), promptID: "p", window: window())
        try j.recordSummary(scope, summary: ConversationSummary(text: "we discussed the gate", coversThroughEventID: 2))
        try j.recordEnded(scope, by: .user)

        let entries = try j.transcript(scope)
        #expect(entries.map(\.id) == entries.map(\.id).sorted())
        #expect(entries.count == 8)
        #expect(entries[0].kind == .turn(speaker: .user, text: "what does the gate do"))
        #expect(entries[1].kind == .turn(speaker: .canvas, text: "it mints a lookup"))
        #expect(entries[2].kind == .lookupStarted(runID: run, verb: .claude, brief: "read the gate"))
        #expect(entries[3].kind == .lookupAnswered(runID: run, spoken: "it forks the session"))
        #expect(entries[4].kind == .dispatchSent(token: "tok", brief: "fix the test"))
        #expect(entries[5].kind == .dispatchClosed(token: "tok", how: "finished"))
        if case let .summary(summary) = entries[6].kind {
            #expect(summary.text == "we discussed the gate")
        } else {
            Issue.record("expected a summary, got \(entries[6].kind)")
        }
        #expect(entries[7].kind == .ended(by: .user))
    }

    /// The interruption must appear in the transcript.
    @Test("an interruption is its own transcript row, with what was heard and what cut it")
    func interruptionFolds() throws {
        let j = try Journal.inMemory()
        try j.recordTurn(scope, speaker: .user, text: "what changes should we do and how would that")
        try j.recordInterrupted(scope, heard: "", by: "what changes need to occur what i really")
        try j.recordTurn(scope, speaker: .canvas, text: "The seed budget is fifty. [interrupted]")
        try j.recordInterrupted(scope, heard: "The seed budget is fifty. [interrupted]", by: "")

        let entries = try j.transcript(scope)
        #expect(entries.count == 4)
        #expect(entries[1].kind == .interrupted(heard: "",
                                                by: "what changes need to occur what i really"),
                "a reply cut under a second commits nothing, and the row still has to say it happened")
        #expect(entries[3].kind == .interrupted(heard: "The seed budget is fifty. [interrupted]", by: ""),
                "a wordless barge-in is the common case — it carries what was heard and no words")
    }

    @Test("a failed and a cancelled lookup both fold, carrying the reason")
    func lookupFailures() throws {
        let j = try Journal.inMemory()
        let failed = UUID(), cancelled = UUID()
        try j.recordFailed(scope, runID: failed, reason: "the fork died")
        try j.recordCancelled(scope, runID: cancelled)
        #expect(try j.transcript(scope).map(\.kind) == [.lookupFailed(runID: failed, reason: "the fork died"),
                                                        .lookupCancelled(runID: cancelled)])
    }

    @Test("a dispatch that was abandoned closes with the reason, not with 'finished'")
    func abandonedDispatch() throws {
        let j = try Journal.inMemory()
        try j.recordAbandoned(scope, token: "tok", reason: "no Stop event in 15 minutes")
        #expect(try j.transcript(scope).map(\.kind)
                == [.dispatchClosed(token: "tok", how: "no Stop event in 15 minutes")])
    }

    /// A dispatch sent from a board carries the board, so the board transcript shows it.
    @Test("a board's transcript now contains the dispatches sent from it, both ends")
    func boardScopedDispatches() throws {
        let j = try Journal.inMemory()
        try j.recordSent(scope, dispatch: PendingDispatch(brief: "add a rate limiter", token: "tok",
                                                          dispatchedAt: Date(), transcriptOffset: 0,
                                                          boardID: board))
        try j.recordAbandoned(scope, token: "tok", reason: "send failed")
        #expect(try j.transcript(scope).map(\.kind)
                == [.dispatchSent(token: "tok", brief: "add a rate limiter"),
                    .dispatchClosed(token: "tok", how: "send failed")])
    }

    @Test("a session-scoped conversation folds by sessionID, and picks up its dispatches")
    func sessionScope() throws {
        let j = try Journal.inMemory()
        try j.recordTurn(.session(id: "solo"), speaker: .user, text: "no board here")
        try j.recordSent(.session(id: "solo"),
                         dispatch: PendingDispatch(brief: "do the thing", token: "tok",
                                                   dispatchedAt: Date(), transcriptOffset: 0))
        // Another conversation, on a board, must not leak into it.
        try j.recordTurn(.board(id: board, sessionID: "other"), speaker: .user, text: "elsewhere")

        #expect(try j.transcript(.session(id: "solo")).map(\.kind)
                == [.turn(speaker: .user, text: "no board here"),
                    .dispatchSent(token: "tok", brief: "do the thing")])
    }

    @Test("card lifecycle events are not conversation and do not appear")
    func cardEventsSkipped() throws {
        let j = try Journal.inMemory()
        let card = UUID()
        try j.recordTurn(scope, speaker: .user, text: "hello")
        try j.append(JournalEvent(sessionID: "s", boardID: board,
                                  kind: .extractionStarted(cardID: card, repoPath: "/repo", sessionName: "n",
                                                           briefExcerpt: "b", window: window(),
                                                           dispatchedAt: Date(), stoppedAt: Date())))
        try j.append(JournalEvent(sessionID: "s", boardID: board, kind: .factsRecorded(cardID: card)))
        #expect(try j.transcript(scope).map(\.kind) == [.turn(speaker: .user, text: "hello")])
    }

    @Test("a row that will not decode is skipped rather than rendered as a turn")
    func quarantinedSkipped() throws {
        let j = try Journal.inMemory()
        try j.recordTurn(scope, speaker: .user, text: "readable")
        try j.recordTurn(scope, speaker: .canvas, text: "about to be corrupted")
        try j.corruptLastRowForTesting()
        #expect(try j.transcript(scope).map(\.kind) == [.turn(speaker: .user, text: "readable")])
    }

    @Test("an empty scope folds to nothing")
    func emptyScope() throws {
        let j = try Journal.inMemory()
        #expect(try j.transcript(scope).isEmpty)
    }

    /// A headless dispatch's reply text appears in the board transcript, in order; driven through the real `OutcomeCoordinator`.
    @MainActor
    @Test("a correlated dispatch folds the agent's reply between sent and closed")
    func correlatedDispatchRecordsTheAgentsReply() throws {
        let j = try Journal.inMemory()
        let tracker = DispatchTracker(ledger: j)
        let coordinator = OutcomeCoordinator(
            tracker: tracker,
            store: JournalOutcomeStore(journal: j),
            extractor: { _ in .failure(.binaryNotFound) }
        )
        coordinator.dispatchLedger = j
        coordinator.conversationLedger = j

        tracker.record(sessionID: "s", boardID: board, brief: "Hi", token: "tok", transcriptOffset: 0)
        let event = StopEvent(
            sessionID: "s", cwd: "/repo",
            // No such file, so the card resolves on a lost source window; the reply must still be recorded.
            transcriptPath: "/tmp/does-not-exist.jsonl", promptID: "p1", receivedAt: Date(),
            lastAssistantMessage: "Hi! What can I do for you?"
        )
        coordinator.handle(event, promptIDForToken: { _, _, _ in "p1" })

        #expect(try j.transcript(scope).map(\.kind)
                == [.dispatchSent(token: "tok", brief: "Hi"),
                    .turn(speaker: .agent, text: "Hi! What can I do for you?"),
                    .dispatchClosed(token: "tok", how: "finished")])
    }

    /// A pasted or dropped image appears in the transcript.
    @Test("an image island the person added folds into the transcript; other canvas objects do not")
    func imageIslandFoldsIntoTranscript() throws {
        let j = try Journal.inMemory()
        let bytes = Data([0x89, 0x50, 0x4E, 0x47])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func created(_ object: CanvasObject) throws -> JournalEvent {
            let json = String(decoding: try encoder.encode(object), as: UTF8.self)
            return JournalEvent(sessionID: "s", boardID: board, kind: .canvasObjectCreated(
                CanvasEventPayload(objectID: object.id, objectJSON: json, revision: 1, author: "user")))
        }
        try j.recordTurn(scope, speaker: .user, text: "look at this")
        try j.append(created(CanvasObject(
            id: "image-1", kind: .island, frame: BoardRect(x: 0, y: 0, width: 10, height: 10),
            label: "Pasted image", author: .user,
            island: .init(minimized: false, islandType: "image",
                          imageData: bytes, imageFilename: "Pasted image"))))
        try j.append(created(CanvasObject(
            id: "note-1", kind: .island, frame: BoardRect(x: 0, y: 0, width: 10, height: 10),
            author: .user, island: .init(minimized: false, islandType: "excalidraw"))))

        #expect(try j.transcript(scope).map(\.kind)
                == [.turn(speaker: .user, text: "look at this"),
                    .image(objectID: "image-1", filename: "Pasted image", data: bytes)])
    }
}
