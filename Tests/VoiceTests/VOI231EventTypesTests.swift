import Foundation
import Testing
@testable import Base
@testable import Work

@Suite("VOI-231 T1: events, reports and consent through Decide.plan")
struct VOI231EventTypesTests {

    static let task = UUID(uuidString: "23100000-0000-0000-0000-000000000001")!
    static let flow = Address(surface: "I1", part: "flow")

    static func plan(_ event: Decide.Event) -> Decide.TurnPlan {
        Decide.plan(.event(event), .empty, .shipped, channels: .shipped)
    }

    @Test("a finished report is its notice at its urgency, to whoever asked; claims and changes are not spoken")
    func finishedReport() {
        let report = Decide.Report(task: Self.task, notice: "BFS rerun: the shortest path is now A, F.",
                                   requestedBy: .person("B"),
                                   claims: [Decide.Claim(text: "Edge A→F shortens the path", source: "bfs.swift")],
                                   changes: [Decide.Report.Change(address: Self.flow, why: "redrew the path")],
                                   outcome: .finished)
        let plan = Self.plan(.report(report, .waitForPause))
        #expect(plan.intent == .answer)
        #expect(plan.source == .event)
        #expect(plan.actor == .person("B"))
        #expect(plan.pieces == [.init(id: "notice", channel: "voice",
                                      content: .line("BFS rerun: the shortest path is now A, F."),
                                      urgency: .waitForPause)])
    }

    @Test("a failed report says its notice the same way")
    func failedReport() {
        let report = Decide.Report(task: Self.task, notice: "The review failed: the branch is gone.", outcome: .failed)
        let plan = Self.plan(.report(report, .waitForPause))
        #expect(plan.intent == .answer)
        #expect(plan.pieces.map(\.content) == [.line("The review failed: the branch is gone.")])
        #expect(plan.pieces.map(\.urgency) == [.waitForPause])
    }

    @Test("a report made the old way holds no claims, no changes and finished")
    func reportDefaults() {
        let report = Decide.Report(task: nil, notice: "Done.")
        #expect(report.claims.isEmpty)
        #expect(report.changes.isEmpty)
        #expect(report.outcome == .finished)
        #expect(report.requestedBy == .localPerson)
        #expect(Decide.Claim(text: "x").source == nil)
    }

    @Test("a meaning-changing change is one voice piece; a cosmetic one says nothing (T6)")
    func change() {
        let plan = Self.plan(.change(Self.flow, by: .person("B"), .added(.edge), .waitForPause))
        #expect(plan.pieces.map(\.content) == [.voice])
        #expect(plan.source == .event)
        let cosmetic = Self.plan(.change(Self.flow, by: .person("B"), .resized, .waitForPause))
        #expect(cosmetic.intent == .noise)
        #expect(cosmetic.pieces.isEmpty)
    }

    @Test("an alert is one line at its urgency")
    func alert() {
        let plan = Self.plan(.alert("CI failed on develop.", .interrupt))
        #expect(plan.pieces.map(\.content) == [.line("CI failed on develop.")])
        #expect(plan.pieces.map(\.urgency) == [.interrupt])
        #expect(plan.pieces.map(\.channel) == ["voice"])
    }

    @Test("consent is one voice question and one decision piece on the island, offered to the task")
    func consent() {
        let question = "The agent wants to send the email to Priya. Should it?"
        let plan = Self.plan(.consent(task: Self.task, .send, question: question, .waitForPause))
        #expect(plan.source == .event)
        #expect(plan.pieces.count == 2)
        let voice = plan.pieces.filter { $0.channel == "voice" }
        let decisions = plan.pieces.filter { if case .decision = $0.content { true } else { false } }
        #expect(voice.map(\.content) == [.line(question)])
        #expect(voice.map(\.urgency) == [.waitForPause])
        #expect(decisions.count == 1)
        #expect(decisions.first?.channel == "island")
        #expect(decisions.first?.content == .decision(question: question, options: ["Yes", "No"]))
        #expect(plan.offer == Decide.Offer(asked: question, kind: .consent(task: Self.task)))
    }

    @Test("consent with no task still asks, and offers nothing a yes could confirm")
    func consentWithoutTask() {
        let plan = Self.plan(.consent(task: nil, .pay, question: "Pay the invoice?", .interrupt))
        #expect(plan.pieces.count == 2)
        #expect(plan.offer == nil)
        #expect(plan.pieces.map(\.urgency).contains(.interrupt))
    }

    @Test("a decision offers yes and no unless told otherwise")
    func decisionDefaults() {
        #expect(Decide.PieceContent.decision(question: "q") == .decision(question: "q", options: ["Yes", "No"]))
    }

    @Test("each effect has a short spoken phrase")
    func effectPhrases() {
        for effect in [Effect.send, .pay, .delete, .publish] {
            #expect(!effect.spoken.isEmpty)
            #expect(effect.spoken.split(separator: " ").count <= 3)
        }
        #expect(Effect.other("force-push to main").spoken == "force-push to main")
    }

    @Test("shipped urgencies: everything waits for a pause except an alert, which interrupts")
    func urgencyDefaults() {
        typealias D = Decide.EventUrgencyDefaults
        #expect(D.urgency(for: .agentFinished) == .waitForPause)
        #expect(D.urgency(for: .agentFailed) == .waitForPause)
        #expect(D.urgency(for: .consent) == .waitForPause)
        #expect(D.urgency(for: .edit) == .waitForPause)
        #expect(D.urgency(for: .alert) == .interrupt)
    }

    @Test("an override replaces the shipped urgency for its kind only")
    func urgencyOverride() {
        typealias D = Decide.EventUrgencyDefaults
        let overrides: [Decide.NoticeKind: Urgency] = [.agentFinished: .showOnly]
        #expect(D.urgency(for: .agentFinished, overrides: overrides) == .showOnly)
        #expect(D.urgency(for: .alert, overrides: overrides) == .interrupt)
        #expect(D.urgency(for: .consent, overrides: overrides) == .waitForPause)
    }

    // MARK: - Contracts

    @Test("an edit changes meaning when it adds, deletes, regroups, renames or rewires")
    func meaningChangingEdits() {
        let meaning: [Decide.ChangeKind] = [.added(.node), .added(.edge), .deleted(.node), .deleted(.edge),
                                            .movedIntoGroup, .movedOutOfGroup, .renamed, .rewired]
        let cosmetic: [Decide.ChangeKind] = [.moved(small: true), .moved(small: false), .resized, .restyled]
        for kind in meaning { #expect(kind.isMeaningChanging, "\(kind)") }
        for kind in cosmetic { #expect(!kind.isMeaningChanging, "\(kind)") }
    }

    @Test("a report can carry a consent request instead of the action")
    func reportConsent() {
        #expect(Decide.Report(task: nil, notice: "x").consent == nil)
        let ask = Decide.ConsentRequest(effect: .send, question: "Send it to Priya?")
        let report = Decide.Report(task: Self.task, notice: "The draft is ready.", consent: ask)
        #expect(report.consent?.effect == .send)
        #expect(report.consent?.question == "Send it to Priya?")
    }

    @Test("stored urgencies apply only while dev mode is on; a stored set missing a kind falls back to shipped")
    func urgencyEffective() {
        typealias D = Decide.EventUrgencyDefaults
        let stored = D(urgencies: [.agentFinished: .showOnly])
        #expect(D.effective(devModeOn: false, stored: stored) == .shipped)
        #expect(D.effective(devModeOn: true, stored: stored) == stored)
        #expect(stored.urgency(for: .agentFinished) == .showOnly)
        #expect(stored.urgency(for: .alert) == .interrupt)
    }

    @Test("the no-op event sink takes any event")
    func noEventSink() {
        let sink: any EventSink = NoEventSink()
        sink.receive(.alert("x", .showOnly))
    }

    @Test("a notice is recorded in activity for its session, finished when raised, and forgotten with it")
    @MainActor
    func activityNotice() {
        let ledger = ActivityLedger()
        let at = Date(timeIntervalSince1970: 1_000)
        ledger.recordNotice(sessionID: "s1", text: "BFS rerun finished.", urgency: .showOnly, task: Self.task, at: at)
        ledger.recordNotice(sessionID: "s1", text: "  ", urgency: .showOnly)
        ledger.recordNotice(sessionID: "s2", text: "Other board.", urgency: .interrupt)
        let entries = ledger.entries(inSession: "s1", lookups: [])
        #expect(entries.count == 1)
        guard case let .notice(notice) = entries.first else {
            Issue.record("expected a notice entry")
            return
        }
        #expect(notice.text == "BFS rerun finished.")
        #expect(notice.urgency == .showOnly)
        #expect(notice.task == Self.task)
        #expect(entries.first?.brief == "BFS rerun finished.")
        #expect(entries.first?.startedAt == at)
        #expect(entries.first?.isRunning == false)
        ledger.forget(sessionID: "s1")
        #expect(ledger.entries(inSession: "s1", lookups: []).isEmpty)
        #expect(ledger.notices.count == 1)
    }
}
