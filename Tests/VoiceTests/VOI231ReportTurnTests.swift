import CoreGraphics
import Foundation
import Testing
@testable import Base
@testable import Stage
@testable import Compose

// "What did it find" does the same with the report's findings.

private let answerID = "answer-1"
private let diffID = "answer-diff"
private let sketchID = "sketch-1"

private let answerDocument = """
root = Card([h, p])
h = CardHeader("Upload", "")
p = Prose("Upload retries three times before it gives up.", [])
"""

private let diffDocument = """
root = Card([h, d1])
h = CardHeader("What changed", "")
d1 = Diff("Sources/App/Upload.swift", "adds the retry", "@@ -1 +1 @@")
"""

private func island(_ id: String, _ label: String, _ text: String, x: Double) -> CanvasObject {
    CanvasObject(id: id, kind: .island, frame: BoardRect(x: x, y: 0, width: 400, height: 300), label: label,
                 author: .model,
                 island: .init(minimized: false, islandType: "openui",
                               document: IslandDocument(text: text, status: .complete,
                                                        source: .authored(jobID: UUID(), model: "m"))))
}

private let node = CanvasObject(id: "n-1", kind: .node, frame: BoardRect(x: 0, y: 400, width: 180, height: 64),
                                label: "Retry queue", author: .model)

private let threeChanges = Decide.Report(
    task: UUID(), notice: "Added retries to upload.",
    claims: [Decide.Claim(text: "Upload had no retry.", source: "Sources/App/Upload.swift"),
             Decide.Claim(text: "Failures were silent.")],
    changes: [Decide.Report.Change(address: Address(surface: answerID, part: "p"), why: "explains the retry"),
              Decide.Report.Change(address: Address(surface: "n-1"), why: "adds the retry queue to the drawing"),
              Decide.Report.Change(address: .file("Sources/App/Upload.swift"), why: "retries a failed upload")])

private let olderReport = Decide.Report(
    task: UUID(), notice: "Renamed the settings page.",
    changes: [Decide.Report.Change(address: .file("Sources/App/Settings.swift"), why: "the old name was unclear")])

private func board(reports: [Decide.Report]) -> Decide.BoardState {
    AppBoardStateProvider.snapshot(
        objects: [island(answerID, "Upload", answerDocument, x: 0), island(diffID, "What changed", diffDocument, x: 600),
                  node],
        islandInView: answerID, subjectIsland: answerID, openTasks: [], walks: WalkStacks(), sketchID: sketchID,
        reports: reports)
}

private func answers(thingOnBoard: String? = nil, target: String? = nil,
                     coverage: JevAnswers.Coverage = .complete) -> JevAnswers {
    JevAnswers(requestIntelligible: 0.95, turnKind: JevAnswers.Choice(.respond, confidence: 0.9),
               target: target.map { JevAnswers.Choice($0, confidence: 0.9) },
               thingOnBoard: thingOnBoard.map { JevAnswers.Choice($0, confidence: 0.9) },
               contextCoverage: JevAnswers.Choice(coverage, confidence: 0.9))
}

private func plan(_ text: String, _ answers: JevAnswers, board: Decide.BoardState) -> Decide.TurnPlan {
    let turn = Decide.Turn(id: UUID(uuidString: "12345678-0000-0000-0000-000000000000")!, text: text,
                           at: Date(timeIntervalSince1970: 1))
    return Decide.plan(.turn(turn, answers, moment: .final, previous: nil), board, .shipped, channels: .shipped)
}

private func cues(_ plan: Decide.TurnPlan) -> CueTable? {
    ReplyProcessor.targetedCueTable(plan: plan, whiteboardTurn: false, anchor: nil) { _, _ in
        CueTable(rows: [CueTable.Row(key: "root", address: Address(surface: answerID, part: "root"), label: "Card")])
    }
}

@Suite("VOI-231 T4: what did it change and why")
struct VOI231ReportTurnTests {

    @Test("The board lists each report's changes and findings as places Jev can name")
    func reportOptions() {
        let state = board(reports: [threeChanges, olderReport])
        let keys = JevAnswers.QuestionContext(board: state, person: .localPerson).places.map(\.key)
        #expect(keys.contains("report-1-changes"))
        #expect(keys.contains("report-1-findings"))
        #expect(keys.contains("report-2-changes"))
        #expect(state.reports.first?.notice == "Added retries to upload.")
    }

    @Test("Three changes give one pointed piece each, in order, each with its address and cue")
    func threeChangesInOrder() {
        let state = board(reports: [threeChanges, olderReport])
        let p = plan("What did it change and why?", answers(thingOnBoard: "report-1-changes"), board: state)
        let shownChange = Address(surface: answerID, part: "p")
        let shownNode = Address(surface: sketchID, part: "n-1")
        let shownDiff = Address(surface: diffID, part: "d1")
        #expect(p.pieces.map(\.id) == ["change:1", "change:2", "change:3"])
        #expect(p.pieces.map(\.target) == [shownChange, shownNode, shownDiff])
        #expect(p.report?.about == .changes)
        #expect(p.grounding == .covered)
        let table = cues(p)
        #expect(table?.rows.map(\.key) == ["change1", "change2", "change3"])
        #expect(table?.rows.map(\.address) == [shownChange, shownNode, shownDiff])
        #expect(p.traceLine.contains("report=report-1:changes"))
    }

    @Test("A change to a file not shown on the board is named; the view does not move")
    func fileNotOnBoard() {
        let state = board(reports: [olderReport])
        let p = plan("What did it change?", answers(thingOnBoard: "report-1-changes"), board: state)
        #expect(p.pieces.map(\.target) == [.file("Sources/App/Settings.swift")])
        #expect(cues(p)?.rows.isEmpty ?? true)
    }

    @Test("What did it find answers from the claims, with their sources")
    func findings() {
        let state = board(reports: [threeChanges])
        let p = plan("What did it find?", answers(thingOnBoard: "report-1-findings"), board: state)
        #expect(p.pieces.map(\.id) == ["finding:1", "finding:2"])
        #expect(p.pieces.first?.target == Address(surface: diffID, part: "d1"))
        #expect(p.report?.about == .findings)
        #expect(cues(p)?.rows.map(\.key) == ["finding1"])
        let prompt = ReplyProcessor.voicePrompt(p, ran: p.actions, board: state, canRecall: false)
        #expect(prompt.contains("Upload had no retry."))
        #expect(prompt.contains("Failures were silent."))
        #expect(prompt.contains("Sources/App/Upload.swift"))
        #expect(!prompt.contains("retries a failed upload"))
    }

    @Test("No report: a plain answer that names no change")
    func noReport() {
        let state = board(reports: [])
        let p = plan("What did it change and why?", answers(coverage: .insufficient), board: state)
        #expect(p.report == nil)
        #expect(p.actions.isEmpty)
        #expect(p.pieces.allSatisfy { $0.content == .voice })
        let prompt = ReplyProcessor.voicePrompt(p, ran: p.actions, board: state, canRecall: false)
        #expect(prompt.contains("No agent report is recorded on this board"))
    }

    @Test("A report the person names is chosen over the newest")
    func namedReport() {
        let state = board(reports: [threeChanges, olderReport])
        let named = plan("What did the settings task change?", answers(target: "report-2-changes"), board: state)
        #expect(named.report?.entry.notice == "Renamed the settings page.")
        let newest = plan("What did it change?", answers(thingOnBoard: "report-1-changes"), board: state)
        #expect(newest.report?.entry.notice == "Added retries to upload.")
    }

    @Test("A whiteboard element id in a change resolves to the whiteboard")
    func whiteboardElementResolved() {
        let state = board(reports: [threeChanges])
        let change = state.reports.first?.changes[1]
        #expect(change?.address == Address(surface: sketchID, part: "n-1"))
        #expect(change?.shown == Address(surface: sketchID, part: "n-1"))
        #expect(change?.name == "Retry queue")
    }

    @Test("The voice receives every change and its why, with the markers")
    func voiceContext() {
        let state = board(reports: [threeChanges])
        let p = plan("What did it change and why?", answers(thingOnBoard: "report-1-changes"), board: state)
        let prompt = ReplyProcessor.voicePrompt(p, ran: p.actions, board: state, canRecall: false)
        for why in ["explains the retry", "adds the retry queue to the drawing", "retries a failed upload"] {
            #expect(prompt.contains(why))
        }
        #expect(prompt.contains("Sources/App/Upload.swift"))
        #expect(prompt.contains("⟨hl:change1⟩"))
        #expect(prompt.contains("⟨hl:change3⟩"))
        #expect(prompt.contains("Added retries to upload."))
    }
}
