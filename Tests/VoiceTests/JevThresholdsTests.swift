import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase

/// Every Jev cut-off can be tuned in dev mode, and only in dev mode.
@Suite("Jev thresholds: tuned cut-offs apply in dev mode only")
struct JevThresholdsTests {

    static func plan(needsWork: Double, thresholds: JevThresholds = .shipped) -> Decide.TurnPlan {
        let answers = JevAnswers(requestIntelligible: 0.93, turnKind: .init(.doWork, confidence: 0.9),
                                 taskSpecified: 0.9, needsWork: needsWork)
        let turn = Decide.Turn(id: UUID(), text: "look into the paste guard")
        return Decide.plan(.turn(turn, answers, moment: .final, previous: nil), .empty,
                           Decide.Thresholds(thresholds, unsureBand: .answer), channels: .shipped)
    }

    static func dispatches(_ plan: Decide.TurnPlan) -> Bool {
        plan.actions.contains { if case .dispatch = $0 { true } else { false } }
    }

    @Test("a lowered send cut dispatches a 0.64 that shipped cuts only offer")
    func loweredSendCutDispatches() throws {
        let shipped = Self.plan(needsWork: 0.64)
        #expect(!Self.dispatches(shipped))
        #expect(shipped.offer?.kind == .sendAgent(brief: "look into the paste guard"))

        var tuned = JevThresholds.shipped
        tuned.backgroundWork = 0.6
        let plan = Self.plan(needsWork: 0.64, thresholds: tuned)
        #expect(Self.dispatches(plan))
        #expect(plan.offer == nil)
    }

    @Test("custom file bands keep a file the shipped bands drop")
    func customFileBandsKeep() {
        let file = BoardFile(sourceID: "doc:docs/ring.md", path: "docs/ring.md", title: "Ring buffer",
                             kind: .doc, date: Date(timeIntervalSince1970: 1_800_000_000),
                             text: "# Ring buffer\n\nFour seconds of audio.", whole: true)
        var shipped = BoardFilesInPlay()
        shipped.admit([file])
        shipped.apply(probabilities: [file.sourceID: 0.25])
        #expect(shipped.files.isEmpty)

        var tuned = JevThresholds.shipped
        tuned.fileDropBelow = 0.1
        tuned.fileKeepAtLeast = 0.2
        var custom = BoardFilesInPlay()
        custom.admit([file])
        custom.apply(probabilities: [file.sourceID: 0.25], thresholds: tuned)
        #expect(custom.files.map(\.sourceID) == [file.sourceID])
        #expect(custom.entries.first?.unsure == 0)
    }

    @Test("dev mode off gives the shipped cut-offs, whatever is stored")
    func devModeOffIsShipped() {
        var stored = JevThresholds.shipped
        stored.backgroundWork = 0.55
        stored.shouldRespond = 0.8
        stored.relevanceFloor = 0.4
        #expect(JevThresholds.effective(devModeOn: false, stored: stored) == .shipped)
        #expect(JevThresholds.effective(devModeOn: true, stored: stored) == stored)
    }
}
