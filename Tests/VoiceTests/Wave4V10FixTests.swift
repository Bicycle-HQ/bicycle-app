import Foundation
import Testing
@testable import Base
@testable import Compose
@testable import Decide
@testable import TestSupport

/// The plan made a new island, but the voice got the overview island's cue table, re-answered its own
/// question from turn 1, and spoke about twelve sentences on a gist budget.
@Suite("Wave 4 v10 fixes")
struct Wave4V10FixTests {

    static let overview = CueMarkerWiringTests.table

    static func plan(_ placement: Decide.Placement, budget: Decide.VoiceBudget = .gistAndNudge,
                     actions: [Decide.Action] = [], intent: Decide.Intent = .answer) -> Decide.TurnPlan {
        Decide.TurnPlan(intent: intent, pieces: [], placement: placement, voiceBudget: budget,
                        actions: actions, source: .final, version: 1, actor: .localPerson)
    }

    // MARK: - 1. Cues target only the plan's island

    @Test("1. island A in view, plan makes a new island: no cue table is read or offered")
    func newIslandGetsNoTable() {
        var reads = 0
        let table = ReplyProcessor.targetedCueTable(plan: Self.plan(.newIsland), whiteboardTurn: false,
                                                  anchor: nil) { _, _ in reads += 1; return Self.overview }
        #expect(table == nil)
        #expect(reads == 0)
    }

    @Test("1. an amend of island B never offers the rows of island A in view")
    func amendOffersOnlyItsIsland() {
        let read: (TurnAnchor?, Bool) -> CueTable? = { _, _ in Self.overview }
        let other = ReplyProcessor.targetedCueTable(plan: Self.plan(.amend(Address(surface: "island-b"))),
                                                  whiteboardTurn: false, anchor: nil, read: read)
        #expect(other == nil)
        var asked: TurnAnchor?
        let same = ReplyProcessor.targetedCueTable(plan: Self.plan(.none, actions: [.show(Address(surface: "answer-1",
                                                                                              part: "f2"))]),
                                                 whiteboardTurn: false, anchor: nil) { anchor, _ in
            asked = anchor
            return Self.overview
        }
        #expect(same == Self.overview)
        #expect(asked?.islandID == "answer-1")
    }

    @Test("1. wiring: an island turn with another island in view sends no table, so nothing is inferred from it")
    func wiringNewIslandSendsNoTable() async throws {
        let sender = ToolMarkupTests.TextsSender([ToolMarkupTests.textStream([
            "The guard drops image turns, and retry has no cap. Want the details?"])])
        let rig = try await CueMarkerWiringTests.rig(sender: sender, size: 3, table: Self.overview)
        let frames = await TurnProgramWiringTests.run("dive deeper into the harnesses", rig: rig)
        let system = try BoardEvidenceTests.systemText(try #require(sender.requests.first))
        #expect(!system.contains(Self.overview.promptBlock), "\(system)")
        let sent = try #require(frames.first { $0 is CueTableFrame } as? CueTableFrame)
        #expect(sent.table == nil)
    }

    // MARK: - 2. A question back the person did not answer

    @Test("2. the voice's earlier question, not answered by a new request, is marked dropped")
    func droppedQuestionRule() {
        let fresh = Self.plan(.newIsland)
        #expect(DecideProcessor.questionDropped(lastReplyAsked: true, plan: fresh, answers: nil))
        #expect(!DecideProcessor.questionDropped(lastReplyAsked: false, plan: fresh, answers: nil))
        let reply = Self.plan(.none, intent: .offerReply(.accept))
        #expect(!DecideProcessor.questionDropped(lastReplyAsked: true, plan: reply, answers: nil))
        let answering = JevAnswers(turnKind: .init(.answerToOffer, confidence: 0.9))
        #expect(!DecideProcessor.questionDropped(lastReplyAsked: true, plan: fresh, answers: answering))
        let prompt = ReplyProcessor.voicePrompt(fresh, ran: [], board: .empty, canRecall: false, questionDropped: true)
        #expect(prompt.contains(ReplyProcessor.droppedQuestionLine))
        let plain = ReplyProcessor.voicePrompt(fresh, ran: [], board: .empty, canRecall: false)
        #expect(!plain.contains(ReplyProcessor.droppedQuestionLine))
    }

    @Test("2. wiring: turn 2 after the voice asked a question carries the drop note; history is unchanged")
    func wiringTurnTwoCarriesDropNote() async throws {
        let sender = ToolMarkupTests.TextsSender([ToolMarkupTests.textStream(["Canvas supports three harnesses."])])
        let rig = try await CueMarkerWiringTests.rig(sender: sender, size: 3, table: nil)
        let question = "It starts at the microphone. Did you mean a ten thousand feet overview?"
        await rig.pipeline.push(LLMRequestFrame(messages: [
            ConversationMessage(role: .user, text: "explain how a turn flows"),
            ConversationMessage(role: .assistant, text: question),
            ConversationMessage(role: .user, text: "dive deeper in harnesses that we support"),
        ], userUtterance: "dive deeper in harnesses that we support"))
        _ = await waitUntil(5) { await rig.types(at: 1).contains("LLMResponseEndFrame") }
        await rig.settle()
        let request = try #require(sender.requests.first)
        let system = try BoardEvidenceTests.systemText(request)
        #expect(system.contains(ReplyProcessor.droppedQuestionLine), "\(system)")
        let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
        #expect(body.contains("ten thousand feet overview?"), "the history keeps the question as said")
    }

    // MARK: - 3. The length budget

    @Test("3. gistAndNudge: speech stops after the first question")
    func gistStopsAtFirstQuestion() {
        var replyGuard = ReplyProcessor.ReplyGuard(limit: .limit(for: .gistAndNudge))
        let out = replyGuard.pass("A. B? C. D?")
        #expect(out == "A. B? ")
        #expect(replyGuard.cut == ["C.", "D?"])
        #expect(replyGuard.pass("E.") == "")
    }

    @Test("3. gistAndNudge: at most two sentences, then the first question; the rest is cut")
    func gistKeepsTwoSentencesAndQuestion() {
        var replyGuard = ReplyProcessor.ReplyGuard(limit: .limit(for: .gistAndNudge))
        #expect(replyGuard.pass("S1. S2. S3. S4. Q?") == "S1. S2. Q? ")
        #expect(replyGuard.cut == ["S3.", "S4."])
        var cued = ReplyProcessor.ReplyGuard(limit: .limit(for: .gistAndNudge))
        #expect(cued.pass("⟨hl:a⟩ S1. S2. ⟨hl:b⟩ S3. Q? R?") == "⟨hl:a⟩ S1. S2. Q? ")
        var noQuestion = ReplyProcessor.ReplyGuard(limit: .limit(for: .gistAndNudge))
        #expect(noQuestion.pass("S1. S2. S3.") == "S1. S2. ")
    }

    @Test("3. short caps at two sentences, one line at one, walk not at all; kept cues stay")
    func sentenceCaps() {
        var short = ReplyProcessor.ReplyGuard(limit: .limit(for: .short))
        #expect(short.pass("⟨hl:a⟩ A. B. ⟨hl:c⟩ C.") == "⟨hl:a⟩ A. B. ")
        var line = ReplyProcessor.ReplyGuard(limit: .limit(for: .oneAcknowledgingLine))
        #expect(line.pass("Got it. I will do that.") == "Got it. ")
        var walk = ReplyProcessor.ReplyGuard(limit: .limit(for: .walk))
        #expect(walk.pass("A? B? C. D.") == "A? B? C. D. ")
    }

    @Test("3. wiring: an island gist reply is spoken up to its first question")
    func wiringGistIsCut() async throws {
        let sender = ToolMarkupTests.TextsSender([ToolMarkupTests.textStream([
            "Canvas supports three harnesses. Want the events first? They pass turns in. Anything else?"])])
        let rig = try await CueMarkerWiringTests.rig(sender: sender, size: 3, table: nil)
        let frames = await TurnProgramWiringTests.run("dive deeper into the harnesses", rig: rig)
        let spoken = TurnProgramWiringTests.spoken(frames)
        #expect(spoken.contains("Want the events first?"), "\(spoken)")
        #expect(!spoken.contains("They pass turns in"), "\(spoken)")
        #expect(!spoken.contains("Anything else"), "\(spoken)")
    }
}
