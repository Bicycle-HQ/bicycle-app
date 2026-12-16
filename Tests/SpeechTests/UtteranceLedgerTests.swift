import Foundation
import Testing
@testable import Base
@testable import Stage

// — the bookkeeping that lets one log line say "#3 played to completion; #4 was cut before 'Shall I go ahead?'".

@Suite("UtteranceLedger")
struct UtteranceLedgerTests {

    private static let modelSentence = UtteranceTag(
        id: 3, owner: nil,
        text: "I can look up the current status of PR number 22 on Git Lab to confirm whether it's merged.")
    private static let question = UtteranceTag(
        id: 4, owner: "F3122BDB",
        text: "This would read from an external system, which can't be undone. "
            + "You want me to verify PR number 22's merge status by checking Git Lab. "
            + "Shall I go ahead? Say yes go ahead, or no stop.")

    @Test("v49: #3 is reported complete, #4 is reported cut at the clause the device reached, with its second sub-chunk never generated")
    func theV49RunBecomesTwoLines() throws {
        var ledger = UtteranceLedger()
        ledger.enqueued(Self.modelSentence)
        ledger.enqueued(Self.question)
        #expect(ledger.outstanding == 2)

        var closedEarly: [UtterancePlayback] = []
        for frame in 0..<70 {
            let result = ledger.generated(utteranceIndex: 0, chunkIndex: 0, chunkCount: 1, frameIndex: frame)
            #expect(result.ordinal == 0, "the model's frames belong to #3")
            closedEarly += result.completed
        }
        for frame in 0..<109 {
            let result = ledger.generated(utteranceIndex: 1, chunkIndex: 0, chunkCount: 2, frameIndex: frame)
            #expect(result.ordinal == 1, "the question's frames belong to #4")
            closedEarly += result.completed
        }
        #expect(closedEarly.isEmpty, "nothing has been played yet, so nothing is complete")

        // The device confirms 93 frames: all 70 of #3, then 23 of #4.
        var reports: [UtterancePlayback] = []
        for _ in 0..<70 {
            if let report = ledger.played(ordinal: 0) { reports.append(report) }
        }
        let modelReport = try #require(reports.first, "#3's last frame played and it was already closed by #4's first")
        #expect(reports.count == 1)
        #expect(modelReport.id == 3)
        #expect(modelReport.isComplete)
        #expect(modelReport.framesGenerated == 70)
        #expect(modelReport.framesPlayed == 70)
        #expect(modelReport.traceLine.hasPrefix("UTTERANCE #3 owner=- PLAYED 70/70 frames — complete"),
                "got: \(modelReport.traceLine)")

        for _ in 0..<23 {
            if let report = ledger.played(ordinal: 1) { reports.append(report) }
        }
        #expect(reports.count == 1, "#4 is still open: more frames may come, and 86 are queued on the device")
        #expect(ledger.outstanding == 1)

        // The gate's timeout cancels the session.
        let cut = ledger.cancelled()
        let questionReport = try #require(cut.first)
        #expect(cut.count == 1)
        #expect(questionReport.id == 4)
        #expect(questionReport.owner == "F3122BDB")
        #expect(questionReport.outcome == .cut)
        #expect(questionReport.framesGenerated == 109)
        #expect(questionReport.framesPlayed == 23)
        #expect(questionReport.chunksStarted == 1)
        #expect(questionReport.chunkCount == 2)
        let excerpt = try #require(questionReport.cutExcerpt)
        #expect(excerpt.contains("|"), "the estimated cut is marked: \(excerpt)")
        #expect(excerpt.replacingOccurrences(of: "|", with: "").contains("external system"),
                "23/109 of the text lands in the first clause, got: \(excerpt)")
        #expect(questionReport.traceLine.hasPrefix("UTTERANCE #4 owner=F3122BDB PLAYED 23/109 frames — cut at ~\""),
                "got: \(questionReport.traceLine)")
        #expect(questionReport.traceLine.contains("chunks=1/2"),
                "the line says the second sub-chunk never started: \(questionReport.traceLine)")
        #expect(ledger.outstanding == 0)
        #expect(ledger.cancelled().isEmpty, "a second cancel has nothing left to report")
    }

    @Test("a text whose frames all played before the next text started is reported when that next frame closes it")
    func completionCanArriveWithTheNextTextsFirstFrame() throws {
        var ledger = UtteranceLedger()
        ledger.enqueued(Self.modelSentence)
        ledger.enqueued(Self.question)
        for frame in 0..<5 {
            _ = ledger.generated(utteranceIndex: 0, chunkIndex: 0, chunkCount: 1, frameIndex: frame)
        }
        for _ in 0..<5 {
            #expect(ledger.played(ordinal: 0) == nil, "still open: the synthesiser may add frames to #3")
        }
        let result = ledger.generated(utteranceIndex: 1, chunkIndex: 0, chunkCount: 1, frameIndex: 0)
        #expect(result.ordinal == 1)
        let report = try #require(result.completed.first)
        #expect(report.id == 3)
        #expect(report.isComplete)
        #expect(report.framesPlayed == 5)
    }

    @Test("the stream finishing closes the last text, which completes on its last played frame")
    func theStreamEndClosesTheTail() throws {
        var ledger = UtteranceLedger()
        ledger.enqueued(Self.question)
        for frame in 0..<3 {
            _ = ledger.generated(utteranceIndex: 0, chunkIndex: 0, chunkCount: 1, frameIndex: frame)
        }
        #expect(ledger.played(ordinal: 0) == nil)
        #expect(ledger.streamFinished().isEmpty, "two frames are still on the device")
        #expect(ledger.played(ordinal: 0) == nil)
        let last = ledger.played(ordinal: 0)
        let report = try #require(last)
        #expect(report.isComplete)
        #expect(report.framesGenerated == 3)
        #expect(report.framesPlayed == 3)
        #expect(report.cutExcerpt == nil)
    }

    @Test("a text that never generated a frame is reported cut with nothing generated")
    func aTextWithNoFramesIsCutNotLost() throws {
        var ledger = UtteranceLedger()
        ledger.enqueued(Self.modelSentence)
        ledger.enqueued(Self.question)
        _ = ledger.generated(utteranceIndex: 0, chunkIndex: 0, chunkCount: 1, frameIndex: 0)
        let cut = ledger.cancelled()
        #expect(cut.count == 2)
        let never = try #require(cut.last)
        #expect(never.id == 4)
        #expect(never.outcome == .cut)
        #expect(never.framesGenerated == 0)
        #expect(never.framesPlayed == 0)
        #expect(never.cutExcerpt == nil)
        #expect(never.traceLine.contains("cut before any audio was generated"), "got: \(never.traceLine)")
    }

    @Test("a clean stream close with zero generated frames is cut, never played to completion")
    func anEmptyUtteranceCannotBeReportedAsHeard() throws {
        var ledger = UtteranceLedger()
        ledger.enqueued(Self.question)

        let report = try #require(ledger.streamFinished().first)
        #expect(report.outcome == .cut)
        #expect(!report.isComplete)
        #expect(report.framesGenerated == 0)
        #expect(report.framesPlayed == 0)
    }

    @Test("without FluidAudio's utterance index, a text starts at its chunk 0 frame 0")
    func theFirstFrameRuleAttributesWithoutAnIndex() {
        var ledger = UtteranceLedger()
        ledger.enqueued(Self.modelSentence)
        ledger.enqueued(Self.question)
        #expect(ledger.generated(utteranceIndex: nil, chunkIndex: 0, chunkCount: 1, frameIndex: 0).ordinal == 0)
        #expect(ledger.generated(utteranceIndex: nil, chunkIndex: 0, chunkCount: 1, frameIndex: 1).ordinal == 0)
        #expect(ledger.generated(utteranceIndex: nil, chunkIndex: 0, chunkCount: 2, frameIndex: 0).ordinal == 1)
        #expect(ledger.generated(utteranceIndex: nil, chunkIndex: 1, chunkCount: 2, frameIndex: 0).ordinal == 1,
                "a second sub-chunk of the same text is not a new text")
    }

    @Test("a frame the ledger cannot attribute is not counted against anyone")
    func anUnattributableFrameIsDropped() {
        var ledger = UtteranceLedger()
        ledger.enqueued(Self.modelSentence)
        #expect(ledger.generated(utteranceIndex: 5, chunkIndex: 0, chunkCount: 1, frameIndex: 0).ordinal == nil)
        #expect(ledger.played(ordinal: 5) == nil)
    }
}
