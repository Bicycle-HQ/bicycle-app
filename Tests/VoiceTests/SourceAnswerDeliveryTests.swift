import Foundation
import Synchronization
import Testing
@testable import Base
@testable import TestSupport

@Suite("One source answer for speech, panel and replay")
struct SourceAnswerDeliveryTests {
    static func record(kind: SourceRecordData.Kind = .document, id: String = "source-a") -> SourceRecord {
        let unit = SourceUnit(id: "limit", kind: .section, label: "§4", title: "Limits")
        return SourceRecord(.init(id: id, kind: kind, title: "Held source", ref: "fixture", units: [unit],
                                  chunks: [.init(unit: unit.id, text: "The evaluation uses one machine.", offset: 0)]))
    }

    static func answer(_ text: String = "The evaluation uses one machine.") -> SourceAnswerText {
        SourceAnswerText(title: "Evaluation limit (§4)", answer: text, steps: [], missing: nil, labels: ["§4"],
                         checks: .off, model: "fixture", ms: 1, failures: [])
    }

    /// A provider that remains pending even when its caller is cancelled.
    final class HeldWriter: Sendable {
        private let continuation = Mutex<CheckedContinuation<SourceAnswerText?, Never>?>(nil)
        var ready: Bool { continuation.withLock { $0 != nil } }
        func write() async -> SourceAnswerText? {
            await withCheckedContinuation { continuation in self.continuation.withLock { $0 = continuation } }
        }
        func finish(_ answer: SourceAnswerText?) {
            let pending = continuation.withLock { current in
                let pending = current
                current = nil
                return pending
            }
            pending?.resume(returning: answer)
        }
    }

    @Test("unchecked paper and diff answers use one attempt and preserve the writer's answer", arguments: [
        SourceRecordData.Kind.document, .diff,
    ])
    func uncheckedAnswerIsTheSharedContent(kind: SourceRecordData.Kind) async throws {
        let record = Self.record(kind: kind)
        let calls = Mutex(0)
        let written = try #require(await SourceAnswerText.writeUnchecked(
            question: "What is the limit?", passages: record.locatedText, hits: record.hits("limit", limit: 1),
            record: record, verdict: false, applies: false, trace: { _ in }, call: { _, _ in
                calls.withLock { $0 += 1 }
                // Deliberately outside the source: checks off must not silently add a semantic review,
                // rebuild or refusal.
                return ("fixture", "TITLE: Scope (§4)\nANSWER: The result needs 37 machines.\nSOURCES: §4")
            }))
        #expect(calls.withLock { $0 } == 1)
        #expect(written.checks == .off)
        #expect(written.speakable(record: record) == "The result needs 37 machines.")
        let panel = written.statements(section: "ask-1").children.joined(separator: "\n")
        #expect(panel.contains(written.speakable(record: record)))
    }

    @Test("an unusable answer fails once, without generating a competing section")
    func unusableAnswerHasNoSecondAttempt() async {
        let record = Self.record()
        let calls = Mutex(0)
        let written = await SourceAnswerText.writeUnchecked(
            question: "What is the limit?", passages: record.locatedText, hits: [], record: record,
            verdict: false, applies: false, trace: { _ in }, call: { _, _ in
                calls.withLock { $0 += 1 }
                return ("fixture", "TITLE: An incomplete answer")
            })
        #expect(written == nil)
        #expect(calls.withLock { $0 } == 1)
    }

    @Test("a completed answer is delivered unchanged")
    func completedAnswer() async {
        let expected = Self.answer()
        #expect(await SourceAnswerDelivery.run { expected } == expected)
    }

    @Test("the deadline returns even when a provider ignores cancellation")
    func deadlineDoesNotWaitForProvider() async {
        let writer = HeldWriter()
        let delivery = Task { await SourceAnswerDelivery.run(timeout: .milliseconds(40)) { await writer.write() } }
        #expect(await waitUntil(2) { writer.ready })
        let result = await delivery.value
        #expect(result == nil)
        // Release the uncooperative provider after delivery has ended.
        writer.finish(Self.answer("A late answer must not be delivered."))
    }

    @Test("cancelling a pending answer returns without waiting for the provider")
    func cancellationDoesNotWaitForProvider() async {
        let writer = HeldWriter()
        let delivery = Task { await SourceAnswerDelivery.run { await writer.write() } }
        #expect(await waitUntil(2) { writer.ready })
        delivery.cancel()
        #expect(await delivery.value == nil)
        writer.finish(Self.answer("An interrupted answer must not be delivered."))
    }

    @Test("a failed publication is terminal and releases the panel waiter")
    func failureDoesNotBecomeALatePanelAnswer() async {
        let store = SourceAnswerStore()
        store.set(nil, key: "turn-a", question: "What is the limit?", recordID: "source-a")
        store.set(Self.answer("A late conflicting answer."), key: "turn-a", question: "What is the limit?",
                  recordID: "source-a")
        #expect(await store.wait(key: "turn-a", atMost: 1) == nil)
        #expect(store.answer(question: "What is the limit?", recordID: "source-a") == nil)
    }

    @Test("replay is scoped to the source and cannot replace a delivered answer")
    func replayUsesItsOwnSource() {
        let store = SourceAnswerStore()
        let first = Self.answer("The paper is limited to one machine.")
        let second = Self.answer("The PR has no recorded execution result.")
        let question = "What was checked?"
        store.set(first, key: "turn-a", question: question, recordID: "paper-a")
        store.set(second, key: "turn-b", question: question, recordID: "pr-b")
        store.set(second, key: "turn-a", question: question, recordID: "paper-a")
        #expect(store.answer(question: question, recordID: "paper-a") == first)
        #expect(store.answer(question: question, recordID: "pr-b") == second)
        #expect(store.answer(question: question, recordID: "other-source") == nil)
    }

    @Test("a failed repeat cannot replay the previous answer as a new answer")
    func failedRepeatDoesNotReplayOlderText() {
        let store = SourceAnswerStore()
        let question = "What was checked?"
        store.set(Self.answer(), key: "old-turn", question: question, recordID: "source-a")
        store.set(nil, key: "new-turn", question: question, recordID: "source-a")
        #expect(store.answer(question: question, recordID: "source-a") == nil)
        #expect(store.answer(key: "old-turn") != nil)
    }

    @Test("question normalization preserves operators but folds case and whitespace")
    func questionOperatorsStayDistinct() {
        let store = SourceAnswerStore()
        let plus = Self.answer("The plus branch.")
        let minus = Self.answer("The minus branch.")
        store.set(plus, key: "plus", question: "What does A + B do?", recordID: "source-a")
        store.set(minus, key: "minus", question: "What does A - B do?", recordID: "source-a")
        #expect(store.answer(question: "  WHAT does A + B  do?\n", recordID: "source-a") == plus)
        #expect(store.answer(question: "What does A - B do?", recordID: "source-a") == minus)
    }

    @Test("starting a repeat removes its old replay while the new answer is pending")
    func newRequestOwnsReplayBeforeItFinishes() {
        let store = SourceAnswerStore()
        let question = "What was checked?"
        store.set(Self.answer(), key: "old", question: question, recordID: "source-a")
        store.begin(key: "new", question: question, recordID: "source-a")
        #expect(store.answer(question: question, recordID: "source-a") == nil)
        #expect(store.answer(key: "old") != nil)
    }

    @Test("an older completion cannot replace or clear a newer answer", arguments: [false, true])
    func olderCompletionCannotTakeReplay(succeeds: Bool) {
        let store = SourceAnswerStore()
        let question = "What was checked?"
        let newer = Self.answer("The answer to the latest request.")
        store.begin(key: "old", question: question, recordID: "source-a")
        store.begin(key: "new", question: question, recordID: "source-a")
        store.set(newer, key: "new", question: question, recordID: "source-a")
        store.set(succeeds ? Self.answer("An older answer.") : nil, key: "old", question: question,
                  recordID: "source-a")
        // An idempotent old registration cannot take the question back either.
        store.begin(key: "old", question: question, recordID: "source-a")
        #expect(store.answer(question: question, recordID: "source-a") == newer)
        #expect((store.answer(key: "old") != nil) == succeeds)
    }

    @Test("source writing and section publication share the visual-answer status pill")
    func sourceProgressUsesVisualStatus() {
        let board = UUID(), op = UUID()
        TurnLedger.begin(op, boardID: board)
        TurnLedger.mark(op, "source_answer_section", .queued)
        TurnLedger.mark(op, "source_answer", .queued)
        #expect(TurnLedger.generations()[board]?.phase == .visualAnswer)
        TurnLedger.mark(op, "source_answer", .done)
        #expect(TurnLedger.generations()[board]?.operationID == op)
        TurnLedger.mark(op, "source_answer_section", .done)
        #expect(TurnLedger.generations()[board] == nil)
    }

    @Test("an old source completion cannot clear or revive the current board's progress")
    func sourceProgressHasOneTurnOwner() {
        let board = UUID(), old = UUID(), current = UUID()
        TurnLedger.begin(old, boardID: board)
        TurnLedger.mark(old, "source_answer", .queued)
        TurnLedger.begin(current, boardID: board)
        TurnLedger.mark(current, "source_answer", .queued)
        TurnLedger.mark(old, "source_answer", .done)
        #expect(TurnLedger.generations()[board]?.operationID == current)
        TurnLedger.hideGeneration(on: board, reason: "test cancellation")
        TurnLedger.mark(current, "source_answer", .firstOutput)
        #expect(TurnLedger.generations()[board] == nil)
        TurnLedger.mark(current, "source_answer", .cancelled)
    }

}
